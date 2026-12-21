import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VeilScanCore

/// One thing the user picked, as the input card shows it.
struct PickedInput: Identifiable {
    let id = UUID()
    var name: String
    var detail: String
    var symbol: String
    var thumbnail: UIImage?
    var item: WorkItem
    /// Security-scoped URL to release when the pick is replaced.
    var scopedURL: URL?
}

/// Set from the main thread, read from the engine's thread.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

/// The two Core ML detectors, loaded once off the main thread.
enum BundledModels {
    static let shared: DeepModels = DeepModels.bundled()
}

@MainActor
final class SessionModel: ObservableObject {
    @Published var inputs: [PickedInput] = []
    @Published var mode: WorkMode = .scan
    @Published var tier: ScanTier = .all
    @Published var deep = false
    @Published var includeText = false
    @Published var budgetText = ""

    @Published var running = false
    @Published var started: Date?
    @Published var stage = ""
    @Published var fraction: Double?
    @Published var loadingPicks = false

    @Published var report: ReportDocument?
    @Published var reportName = "veilscan.json"
    @Published var shareURL: URL?
    @Published var errorText: String?
    @Published var notice: String?
    @Published var lastWall: TimeInterval?
    @Published var copiedJSON = false
    @Published var copiedText = false

    private var cancelFlag: CancelFlag?
    private var runToken = UUID()

    var canRun: Bool { !running && !loadingPicks && !inputs.isEmpty }

    var jsonText: String { report?.jsonText ?? "" }

    // MARK: - Picking

    /// Photos arrive as the original file bytes. Nothing is re-encoded.
    func adopt(photos: [PhotosPickerItem]) {
        guard !photos.isEmpty else { return }
        loadingPicks = true
        errorText = nil
        Task {
            var picked: [PickedInput] = []
            var failed = 0
            for (index, photo) in photos.enumerated() {
                guard let data = try? await photo.loadTransferable(type: Data.self) else {
                    failed += 1
                    continue
                }
                let type = photo.supportedContentTypes.first
                let ext = type?.preferredFilenameExtension ?? "img"
                let name = photos.count == 1 ? "photo.\(ext)" : "photo-\(index + 1).\(ext)"
                let kind = type?.localizedDescription ?? "Image"
                picked.append(
                    PickedInput(
                        name: name,
                        detail: "\(kind), \(ReportFormat.bytes(data.count))",
                        symbol: "photo",
                        thumbnail: Thumbnail.make(data: data),
                        item: WorkItem(name: name, source: .bytes([UInt8](data)))
                    ))
            }
            replaceInputs(picked)
            loadingPicks = false
            if failed > 0 {
                errorText = failed == photos.count
                    ? "Could not load the original data of the selected photo."
                    : "\(failed) of \(photos.count) photos could not be loaded."
            }
        }
    }

    func adopt(urls: [URL]) {
        guard !urls.isEmpty else { return }
        errorText = nil
        var picked: [PickedInput] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentTypeKey])
            let isFolder = values?.isDirectory ?? url.hasDirectoryPath
            let name = url.lastPathComponent
            if isFolder {
                let count = (try? FileManager.default.contentsOfDirectory(atPath: url.path).count) ?? 0
                picked.append(
                    PickedInput(
                        name: name,
                        detail: "Folder, \(count) item\(count == 1 ? "" : "s")",
                        symbol: "folder",
                        thumbnail: nil,
                        item: WorkItem(name: name, source: .folder(url)),
                        scopedURL: scoped ? url : nil
                    ))
                continue
            }
            let type = values?.contentType
            let kind = type?.localizedDescription ?? (url.pathExtension.isEmpty ? "File" : url.pathExtension.uppercased())
            let size = values?.fileSize.map { ReportFormat.bytes($0) } ?? "unknown size"
            let isImage = type?.conforms(to: .image) ?? false
            picked.append(
                PickedInput(
                    name: name,
                    detail: "\(kind), \(size)",
                    symbol: Self.symbol(for: type),
                    thumbnail: isImage ? Thumbnail.make(url: url) : nil,
                    item: WorkItem(name: name, source: .file(url)),
                    scopedURL: scoped ? url : nil
                ))
        }
        replaceInputs(picked)
    }

    func clearInputs() {
        replaceInputs([])
    }

    private func replaceInputs(_ picked: [PickedInput]) {
        for input in inputs {
            input.scopedURL?.stopAccessingSecurityScopedResource()
        }
        inputs = picked
        if picked.count > 1 || picked.first?.item.isFolder == true {
            if mode == .decode || mode == .hunt { mode = .casework }
        }
    }

    private static func symbol(for type: UTType?) -> String {
        guard let type else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .archive) || type.conforms(to: .zip) { return "doc.zipper" }
        return "doc"
    }

    // MARK: - Running

    func run() {
        guard canRun else { return }
        let budget: Int?
        do {
            budget = try WorkRequest.parseBudget(budgetText)
        } catch {
            errorText = error.localizedDescription
            return
        }
        let request = WorkRequest(
            mode: mode,
            items: inputs.map(\.item),
            tier: tier,
            deep: deep,
            budgetMs: budget,
            includeText: includeText
        )
        let name = request.exportName()
        let wantsModels = mode == .scan && tier == .all

        running = true
        started = Date()
        stage = "Starting"
        fraction = nil
        errorText = nil
        notice = nil
        report = nil
        shareURL = nil
        lastWall = nil

        let flag = CancelFlag()
        cancelFlag = flag
        let token = UUID()
        runToken = token
        let begun = Date()
        let control = RunControl(
            isCancelled: { flag.isSet },
            progress: { [weak self] stage, fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.runToken == token, self.running else { return }
                    self.stage = stage
                    self.fraction = fraction
                }
            }
        )
        Task.detached(priority: .userInitiated) { [weak self] in
            var work = request
            if wantsModels {
                work.models = BundledModels.shared
            }
            let ready = work
            let outcome = Result { try VeilRunner.run(ready, control: control) }
            let wall = Date().timeIntervalSince(begun)
            await self?.finish(outcome, name: name, wall: wall, token: token)
        }
    }

    func cancel() {
        cancelFlag?.set()
        if running { stage = "Cancelling" }
    }

    private func finish(_ outcome: Result<ReportDocument, Error>, name: String, wall: TimeInterval, token: UUID) {
        guard token == runToken else { return }
        running = false
        started = nil
        cancelFlag = nil
        lastWall = wall
        switch outcome {
        case .success(let document):
            report = document
            notice = document.notice
            reportName = name
            shareURL = Self.writeShareFile(document.jsonText, name: name)
        case .failure(let error):
            if let work = error as? WorkError, work.cancelled {
                notice = "Cancelled."
            } else {
                errorText = error.localizedDescription
            }
        }
    }

    /// The report as a file in the app's temporary folder, for the share sheet.
    private static func writeShareFile(_ text: String, name: String) -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reports", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(name)
            try Data(text.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - Clipboard

    func copyJSON() {
        guard report != nil else { return }
        UIPasteboard.general.string = jsonText
        copiedJSON = true
        resetCopyFlags()
    }

    func copyText(_ text: String) {
        UIPasteboard.general.string = text
        copiedText = true
        resetCopyFlags()
    }

    private func resetCopyFlags() {
        Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            copiedJSON = false
            copiedText = false
        }
    }
}

/// Small previews for the input card, made by ImageIO without decoding the full image.
enum Thumbnail {
    static func make(data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return make(source)
    }

    static func make(url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return make(source)
    }

    private static func make(_ source: CGImageSource) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 240,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// The report as a document for the system's export panel.
struct JSONReportFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var text: String

    init(text: String) {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
