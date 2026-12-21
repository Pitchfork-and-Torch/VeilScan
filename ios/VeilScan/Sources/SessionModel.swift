import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VeilScanCore

enum StudioMode: String, CaseIterable, Identifiable {
    case scan
    case decode
    case hunt
    case casework
    case hide

    var id: String { rawValue }

    var title: String {
        switch self {
        case .scan: return "Scan"
        case .decode: return "Decode"
        case .hunt: return "Hunt"
        case .casework: return "Case"
        case .hide: return "Hide"
        }
    }

    var blurb: String {
        switch self {
        case .scan:
            return "Does this image contain an invisible watermark? Several images are scanned as a batch."
        case .decode:
            return "Recover keyless plaintext from LSB, bit-plane QR, JSteg, PNG text, a JPEG comment, or a message hidden here."
        case .hunt:
            return "Extract hidden text, files, and metadata. A cap stops the work and is named."
        case .casework:
            return "Hunt every file in a folder. A single file is hunted, and the report says so."
        case .hide:
            return "Hide your own message in an image or a file. The new file stays on this device. Nothing is removed."
        }
    }

    var work: WorkMode? {
        switch self {
        case .scan: return .scan
        case .decode: return .decode
        case .hunt: return .hunt
        case .casework: return .casework
        case .hide: return nil
        }
    }
}

struct HiddenFile {
    var name: String
    var data: Data
    var note: String
    var verified: Bool
    var recovered: String?
    var shareURL: URL?
}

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
    @Published var mode: StudioMode = .scan
    @Published var tier: ScanTier = .all
    @Published var deep = false
    @Published var includeText = false
    @Published var budgetText = ""
    @Published var message = ""
    @Published var usePassphrase = false
    @Published var passphrase = ""
    @Published var hideMethod: HideMethod = .lsb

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
    @Published var hidden: HiddenFile?
    @Published var signalMap: SignalMap?
    @Published var mapImage: UIImage?

    private var cancelFlag: CancelFlag?
    private var runToken = UUID()

    var canRun: Bool {
        if running || loadingPicks || inputs.isEmpty { return false }
        if mode == .hide {
            let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return inputs.count == 1 && inputs[0].item.isFolder == false && !text.isEmpty
        }
        return true
    }

    var openPassphrase: String {
        passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
    }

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
            if mode == .decode || mode == .hunt || mode == .hide { mode = .casework }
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
        if mode == .hide {
            embed()
            return
        }
        guard canRun, let workMode = mode.work else { return }
        let budget: Int?
        do {
            budget = try WorkRequest.parseBudget(budgetText)
        } catch {
            errorText = error.localizedDescription
            return
        }
        let request = WorkRequest(
            mode: workMode,
            items: inputs.map(\.item),
            tier: tier,
            deep: deep,
            budgetMs: budget,
            includeText: includeText,
            passphrase: usePassphrase ? openPassphrase : ""
        )
        let name = request.exportName()
        let wantsModels = workMode == .scan && tier == .all
        let singleImage = workMode == .scan && request.items.count == 1 && request.items[0].isFolder == false

        running = true
        started = Date()
        stage = "Starting"
        fraction = nil
        errorText = nil
        notice = nil
        report = nil
        shareURL = nil
        lastWall = nil
        hidden = nil
        signalMap = nil
        mapImage = nil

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
            let outcome = Result { () -> (ReportDocument, SignalMap?, Data?) in
                let document = try VeilRunner.run(ready, control: control)
                var map: SignalMap?
                var preview: Data?
                if singleImage {
                    let bytes = try ready.items[0].load()
                    preview = Data(bytes)
                    map = SignalMapBuilder.build(data: bytes)
                }
                return (document, map, preview)
            }
            let wall = Date().timeIntervalSince(begun)
            await self?.finish(outcome, name: name, wall: wall, token: token)
        }
    }

    func embed() {
        guard canRun, let input = inputs.first else { return }
        let phrase = usePassphrase ? openPassphrase : ""
        if usePassphrase && phrase.isEmpty {
            errorText = "Enter a passphrase, or turn protection off."
            return
        }
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let method = hideMethod
        let item = input.item
        let sourceName = input.name

        running = true
        started = Date()
        stage = "Hiding the message"
        fraction = nil
        errorText = nil
        notice = nil
        report = nil
        shareURL = nil
        lastWall = nil
        hidden = nil
        signalMap = nil
        mapImage = nil

        let flag = CancelFlag()
        cancelFlag = flag
        let token = UUID()
        runToken = token
        let begun = Date()
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = Result { () -> (HideOutput, Bool, String?) in
                let bytes = try item.load()
                let output = try HideMessage.embed(
                    data: bytes, name: sourceName, message: text, method: method, passphrase: phrase)
                let decoded = KeylessDecoder.decode(output.bytes, passphrase: phrase.isEmpty ? nil : phrase)
                return (output, decoded.text == text, decoded.text)
            }
            let wall = Date().timeIntervalSince(begun)
            await self?.finishEmbed(outcome, wall: wall, token: token)
        }
    }

    func cancel() {
        cancelFlag?.set()
        if running { stage = "Cancelling" }
    }

    private func finish(
        _ outcome: Result<(ReportDocument, SignalMap?, Data?), Error>, name: String, wall: TimeInterval, token: UUID
    ) {
        guard token == runToken else { return }
        running = false
        started = nil
        cancelFlag = nil
        lastWall = wall
        switch outcome {
        case .success(let payload):
            report = payload.0
            notice = payload.0.notice
            reportName = name
            shareURL = Self.writeShareFile(payload.0.jsonText, name: name)
            signalMap = payload.1
            if let data = payload.2 {
                mapImage = UIImage(data: data) ?? inputs.first?.thumbnail
            }
        case .failure(let error):
            if let work = error as? WorkError, work.cancelled {
                notice = "Cancelled."
            } else {
                errorText = error.localizedDescription
            }
        }
    }

    private func finishEmbed(_ outcome: Result<(HideOutput, Bool, String?), Error>, wall: TimeInterval, token: UUID) {
        guard token == runToken else { return }
        let cancelled = cancelFlag?.isSet == true
        running = false
        started = nil
        cancelFlag = nil
        lastWall = wall
        if cancelled {
            notice = "Cancelled."
            return
        }
        switch outcome {
        case .success(let payload):
            let output = payload.0
            let data = Data(output.bytes)
            let url = Self.writeDataFile(data, name: output.filename)
            hidden = HiddenFile(
                name: output.filename, data: data, note: output.note, verified: payload.1, recovered: payload.2,
                shareURL: url)
            notice = payload.1 ? "Decode read the message back from the new file." : "The new file was written, but decode did not read the message back."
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

    private static func writeDataFile(_ data: Data, name: String) -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hidden", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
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

struct ByteFile: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
