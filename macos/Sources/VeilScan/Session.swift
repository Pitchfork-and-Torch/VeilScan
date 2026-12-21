import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct InputItem: Equatable {
    var url: URL
    var name: String
    var typeDescription: String
    var sizeDescription: String
    var isDirectory: Bool
    var isImage: Bool
    var preview: NSImage

    static func == (lhs: InputItem, rhs: InputItem) -> Bool {
        lhs.url == rhs.url && lhs.name == rhs.name && lhs.sizeDescription == rhs.sizeDescription
    }
}

/// Hops engine callbacks onto the main actor without capturing the session in a sendable task.
final class SessionBridge: @unchecked Sendable {
    private weak var session: SessionModel?

    init(_ session: SessionModel) {
        self.session = session
    }

    func log(_ line: String) {
        let session = self.session
        DispatchQueue.main.async {
            session?.appendLog(line)
        }
    }

    func finish(_ result: EngineResult, kind: ReportKind, notice: String?, wall: TimeInterval) {
        let session = self.session
        DispatchQueue.main.async {
            session?.finish(result, kind: kind, notice: notice, wall: wall)
        }
    }
}

@MainActor
final class SessionModel: ObservableObject {
    @Published var input: InputItem?
    @Published var mode: WorkMode = .scan
    @Published var tier: ScanTier = .all
    @Published var deep = false
    @Published var includeText = false
    @Published var budgetText = ""
    @Published var running = false
    @Published var started: Date?
    @Published var logText = ""
    @Published var errorText: String?
    @Published var notice: String?
    @Published var rawJSON = ""
    @Published var report: ReportDocument?
    @Published var lastWall: TimeInterval?
    @Published var selectedBatchID: String?
    @Published var selectedCaseID: String?
    @Published var copiedJSON = false
    @Published var copiedText = false
    @Published var showLocationMap = true
    @Published var mapLayer: MapLayer = .combined
    @Published var location: LocationMap?
    @Published var locationImage: NSImage?
    @Published var mapping = false
    @Published var locationNote: String?

    private var control: RunControl?
    private var logLines: [String] = []
    private var scopeURL: URL?

    var runtimeLabel: String {
        if VeilEngine.bundledPython() != nil {
            return "Bundled runtime"
        }
        if let override = VeilEngine.overridePython() {
            return override.path
        }
        return "Runtime missing"
    }

    var runtimeMissing: Bool {
        VeilEngine.resolvePython() == nil
    }

    func adopt(url: URL) {
        scopeURL?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource()
        scopeURL = url
        input = InputItem.load(url)
        errorText = nil
        clearLocation()
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose a file for VeilScan."
        if panel.runModal() == .OK, let url = panel.url {
            adopt(url: url)
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Folder"
        panel.message = "Choose a folder. Scan batches the images. Case hunts every file."
        if panel.runModal() == .OK, let url = panel.url {
            adopt(url: url)
        }
    }

    func choosePython() {
        guard VeilEngine.bundledPython() == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use Python"
        panel.message = "The bundled runtime is missing. Choose a local Python 3.12 that can run VeilScan."
        if panel.runModal() == .OK, let url = panel.url {
            VeilEngine.storeOverride(url)
            objectWillChange.send()
        }
    }

    func run() {
        guard !running else { return }
        guard let input else {
            errorText = "Drop a file or folder, or use Open."
            return
        }
        guard let python = VeilEngine.resolvePython() else {
            errorText = "The bundled Python runtime is missing. Choose a local Python, or reinstall VeilScan."
            return
        }
        let budget: Int?
        do {
            budget = try parsedBudget()
        } catch {
            errorText = error.localizedDescription
            return
        }
        let request = VeilRequest(
            mode: mode,
            input: input.url,
            isDirectory: input.isDirectory,
            deep: deep,
            budgetMs: budget,
            includeText: includeText,
            tier: tier.rawValue
        )
        let command: VeilCommand
        do {
            command = try VeilCommand.make(request)
        } catch {
            errorText = error.localizedDescription
            return
        }

        running = true
        started = Date()
        errorText = nil
        notice = command.notice
        report = nil
        rawJSON = ""
        lastWall = nil
        selectedBatchID = nil
        selectedCaseID = nil
        logLines = []
        logText = ""
        clearLocation()
        let control = RunControl()
        self.control = control
        let arguments = command.arguments
        let kind = command.kind
        let runNotice = command.notice
        let wallStart = Date()

        let bridge = SessionBridge(self)
        Task.detached(priority: .userInitiated) {
            let result = VeilEngine.execute(
                python: python,
                arguments: arguments,
                cancel: control,
                onStderrLine: { line in
                    bridge.log(line)
                }
            )
            bridge.finish(result, kind: kind, notice: runNotice, wall: Date().timeIntervalSince(wallStart))
        }
    }

    func cancel() {
        control?.cancel()
    }

    func copyJSON() {
        guard !rawJSON.isEmpty else { return }
        paste(rawJSON)
        copiedJSON = true
        resetCopyFlag()
    }

    func copyDecodedText(_ text: String) {
        paste(text)
        copiedText = true
        resetCopyFlag()
    }

    func exportJSON() {
        guard !rawJSON.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = defaultExportName()
        panel.prompt = "Export"
        panel.message = "Save the raw VeilScan JSON report."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try rawJSON.data(using: .utf8)?.write(to: url, options: .atomic)
        } catch {
            errorText = "Could not save the report. \(error.localizedDescription)"
        }
    }

    fileprivate func finish(_ result: EngineResult, kind: ReportKind, notice: String?, wall: TimeInterval) {
        running = false
        started = nil
        control = nil
        lastWall = wall
        if result.cancelled {
            self.notice = "Cancelled."
            errorText = nil
            return
        }
        guard result.exitCode == 0 else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            errorText = detail.isEmpty
                ? "VeilScan exited with status \(result.exitCode)."
                : String(detail.suffix(4000))
            return
        }
        do {
            report = try ReportDocument.parse(stdout: result.stdout, kind: kind, notice: notice)
            self.notice = notice
            let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            rawJSON = trimmed.isEmpty ? "" : trimmed + "\n"
            if let first = report?.caseBody?.files.first?.id {
                selectedCaseID = first
            }
            if let first = report?.batch.first?.id {
                selectedBatchID = first
            }
            if (kind == .scan || kind == .decode), let input, input.isImage, !input.isDirectory {
                scheduleLocation()
            } else {
                clearLocation()
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private var mapToken = UUID()

    private func clearLocation() {
        mapToken = UUID()
        location = nil
        locationImage = nil
        mapping = false
        locationNote = nil
    }

    private func scheduleLocation() {
        guard let input, input.isImage, !input.isDirectory else {
            clearLocation()
            return
        }
        let token = UUID()
        mapToken = token
        mapping = true
        location = nil
        locationImage = nil
        locationNote = nil
        let url = input.url
        Task { @MainActor in
            do {
                let loaded = try ImageBytes.load(url: url, readPixels: true)
                guard self.mapToken == token else { return }
                guard let raster = loaded.raster else {
                    self.mapping = false
                    self.locationNote = "This image did not yield a pixel map."
                    return
                }
                let file = loaded.data
                let image = ImageBytes.preview(raster)
                let built = await Task.detached(priority: .userInitiated) {
                    LocationGrid.analyze(raster: raster, file: file)
                }.value
                guard self.mapToken == token else { return }
                self.location = built
                self.locationImage = image
                self.mapping = false
            } catch {
                guard self.mapToken == token else { return }
                self.mapping = false
                self.location = nil
                self.locationImage = nil
                self.locationNote = error.localizedDescription
            }
        }
    }

    fileprivate func appendLog(_ line: String) {
        logLines.append(line)
        if logLines.count > 200 {
            logLines.removeFirst(logLines.count - 200)
        }
        logText = logLines.joined(separator: "\n")
    }

    private func parsedBudget() throws -> Int? {
        let text = budgetText.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return nil }
        guard let value = Int(text), value > 0 else {
            throw CommandError.message("Budget must be a positive number of milliseconds, or left blank for the default.")
        }
        return value
    }

    private func paste(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
    }

    private func resetCopyFlag() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            copiedJSON = false
            copiedText = false
        }
    }

    private func defaultExportName() -> String {
        let stem = input?.name ?? "veilscan"
        switch mode {
        case .scan: return "\(stem)-scan.json"
        case .decode: return "\(stem)-decode.json"
        case .hunt: return "\(stem)-hunt.json"
        case .casework: return "\(stem)-case.json"
        }
    }
}

extension InputItem {
    static func load(_ url: URL) -> InputItem {
        let values = try? url.resourceValues(forKeys: [
            .isDirectoryKey, .fileSizeKey, .localizedTypeDescriptionKey, .contentTypeKey,
        ])
        let isDirectory = values?.isDirectory ?? url.hasDirectoryPath
        let type: String
        let size: String
        let isImage: Bool
        if isDirectory {
            isImage = false
        } else if values?.contentType?.conforms(to: .image) == true {
            isImage = true
        } else {
            let ext = url.pathExtension.lowercased()
            isImage = ["png", "jpg", "jpeg", "webp", "gif", "bmp", "tif", "tiff", "heic", "heif"].contains(ext)
        }
        if isDirectory {
            type = "Folder"
            let children = try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
            size = "\(children?.count ?? 0) items"
        } else {
            type = values?.localizedTypeDescription
                ?? values?.contentType?.localizedDescription
                ?? (url.pathExtension.isEmpty ? "File" : url.pathExtension.uppercased() + " file")
            if let bytes = values?.fileSize {
                size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            } else {
                size = "Unknown size"
            }
        }
        return InputItem(
            url: url,
            name: url.lastPathComponent,
            typeDescription: type,
            sizeDescription: size,
            isDirectory: isDirectory,
            isImage: isImage,
            preview: preview(for: url, isDirectory: isDirectory)
        )
    }

    private static func preview(for url: URL, isDirectory: Bool) -> NSImage {
        if !isDirectory {
            let ext = url.pathExtension.lowercased()
            let images: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "bmp", "tif", "tiff", "heic"]
            if images.contains(ext), let image = NSImage(contentsOf: url), image.isValid {
                return image
            }
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}
