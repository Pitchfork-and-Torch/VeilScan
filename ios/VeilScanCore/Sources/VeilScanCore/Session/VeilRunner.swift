import Foundation

/// Runs one request through the engine and returns the report.
///
/// This is the single entry point a user interface needs. It blocks until the work is
/// done, so call it off the main thread. `control` carries cancellation and progress.
public enum VeilRunner {
    /// Extensions a folder scan picks up. Same set as `veilscan.image_io.IMAGE_EXTS`.
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "bmp", "tif", "tiff"]

    public static func run(_ request: WorkRequest, control: RunControl = .none) throws -> ReportDocument {
        guard !request.items.isEmpty else {
            throw WorkError("Pick a photo, a file, or a folder first.")
        }
        let document: ReportDocument
        switch request.mode {
        case .scan:
            document = try scan(request, control: control)
        case .decode:
            document = try decode(request, control: control)
        case .hunt:
            document = try hunt(request, control: control, notice: nil)
        case .casework:
            document = try casework(request, control: control)
        }
        if control.isCancelled() { throw WorkError.wasCancelled }
        return document
    }

    // MARK: - Scan

    private static func scanOptions(_ request: WorkRequest, control: RunControl) -> ScanOptions {
        ScanOptions(tier: request.tier.rawValue, models: request.models, control: control)
    }

    private static func scan(_ request: WorkRequest, control: RunControl) throws -> ReportDocument {
        if request.items.count == 1, !request.items[0].isFolder {
            let data = try request.items[0].load()
            control.progress("Scanning \(request.items[0].name)", nil)
            let result = try scanFailureAsWorkError {
                try ScanEngine.analyze(data: data, options: scanOptions(request, control: control))
            }
            return try ReportDocument(kind: .scan, json: result.toJSON())
        }
        let files = try imageFiles(request.items)
        var rows: [JSONValue] = []
        // Per-detector progress would fight with the per-file bar, so a batch only forwards cancellation.
        let quiet = RunControl(isCancelled: control.isCancelled)
        for (index, file) in files.enumerated() {
            if control.isCancelled() { throw WorkError.wasCancelled }
            control.progress("Scanning \(file.rel)", Double(index) / Double(max(files.count, 1)))
            var row = JSONObject()
            row["path"] = .string(file.rel)
            do {
                let data = try file.item.load()
                let json = try ScanEngine.analyze(data: data, options: scanOptions(request, control: quiet)).toJSON()
                for key in ["present", "score", "confidence", "uncertainty", "policy"] {
                    row[key] = json[key] ?? .null
                }
            } catch {
                row["present"] = .bool(false)
                row["score"] = .double(0)
                row["confidence"] = .double(0)
                row["uncertainty"] = .double(0)
                row["policy"] = .null
                row["error"] = .string(describe(error))
            }
            rows.append(.object(row))
        }
        return try ReportDocument(kind: .batch, json: .array(rows))
    }

    private struct ListedFile {
        var rel: String
        var item: WorkItem
    }

    /// Images of a batch: every picked file, plus the image files under each picked folder.
    private static func imageFiles(_ items: [WorkItem]) throws -> [ListedFile] {
        var out: [ListedFile] = []
        for item in items {
            switch item.source {
            case .bytes, .file:
                out.append(ListedFile(rel: item.name, item: item))
            case .folder(let root):
                for file in FolderWalk.files(under: root) {
                    let ext = (file.rel as NSString).pathExtension.lowercased()
                    if imageExtensions.contains(ext) {
                        let name = (file.rel as NSString).lastPathComponent
                        out.append(ListedFile(rel: file.rel, item: WorkItem(name: name, source: .file(file.url))))
                    }
                }
            }
        }
        return out
    }

    // MARK: - Decode

    private static func decode(_ request: WorkRequest, control: RunControl) throws -> ReportDocument {
        guard request.items.count == 1, !request.items[0].isFolder else {
            throw WorkError("Decode reads one file. Pick one image, or switch to Case for a folder.")
        }
        let data = try request.items[0].load()
        control.progress("Decoding \(request.items[0].name)", nil)
        let result = KeylessDecoder.decode(data, control: control, passphrase: phrase(request.passphrase))
        return try ReportDocument(kind: .decode, json: result.toJSON())
    }

    // MARK: - Hunt and case

    private static func hunt(_ request: WorkRequest, control: RunControl, notice: String?) throws -> ReportDocument {
        guard request.items.count == 1, !request.items[0].isFolder else {
            throw WorkError("Hunt reads one file. Switch to Case for a folder or several files.")
        }
        let item = request.items[0]
        let data = try item.load()
        control.progress("Hunting \(item.name)", nil)
        let options = HuntOptions(
            deep: request.deep, wallMs: request.budgetMs, control: control, passphrase: phrase(request.passphrase))
        let result: HuntResult
        do {
            result = try Hunt.run(data: data, path: item.name, options: options)
        } catch {
            throw WorkError(describe(error))
        }
        return try ReportDocument(kind: .hunt, json: result.toJSON(), notice: notice)
    }

    private static func casework(_ request: WorkRequest, control: RunControl) throws -> ReportDocument {
        if request.items.count == 1, !request.items[0].isFolder {
            return try hunt(request, control: control, notice: "Case looks at a folder. This file was hunted instead.")
        }
        let options = CaseOptions(
            deep: request.deep, includeText: request.includeText, wallMs: request.budgetMs, control: control,
            passphrase: phrase(request.passphrase))
        if request.items.count == 1, case .folder(let root) = request.items[0].source {
            let json = CaseHunt.run(folder: root, options: options)
            return try ReportDocument(kind: .caseReport, json: json)
        }
        var files: [CaseFile] = []
        var staged: [URL] = []
        defer { staged.forEach { try? FileManager.default.removeItem(at: $0) } }
        for item in request.items {
            switch item.source {
            case .file(let url):
                files.append(CaseFile(url: url, rel: item.name))
            case .folder(let root):
                for file in FolderWalk.files(under: root) {
                    files.append(CaseFile(url: file.url, rel: item.name + "/" + file.rel))
                }
            case .bytes(let bytes):
                // A case reads files one at a time from disk, so in-memory picks are staged first.
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("veilscan-case-\(UUID().uuidString)")
                do {
                    try Data(bytes).write(to: url, options: .atomic)
                } catch {
                    throw WorkError("Could not stage \(item.name). \(error.localizedDescription)")
                }
                staged.append(url)
                files.append(CaseFile(url: url, rel: item.name))
            }
        }
        let json = CaseHunt.run(files: files, rootLabel: "\(request.items.count) picked items", options: options)
        return try ReportDocument(kind: .caseReport, json: json)
    }

    // MARK: - Errors

    private static func scanFailureAsWorkError<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as WorkError {
            throw error
        } catch {
            throw WorkError(describe(error))
        }
    }

    private static func phrase(_ text: String) -> String? {
        text.isEmpty ? nil : text
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? ImageDecodeError { return error.message }
        if let error = error as? LocalizedError, let text = error.errorDescription { return text }
        return String(describing: error)
    }
}

/// Files under a folder in the order Python's `sorted(root.rglob("*"))` yields them.
public enum FolderWalk {
    public struct Entry: Sendable {
        public var url: URL
        /// Path relative to the root, with "/" separators.
        public var rel: String
    }

    public static func files(under root: URL) -> [Entry] {
        var out: [Entry] = []
        collect(root, prefix: [], into: &out)
        // pathlib compares paths part by part.
        out.sort { lhs, rhs in
            lhs.rel.split(separator: "/").map(String.init).lexicographicallyPrecedes(
                rhs.rel.split(separator: "/").map(String.init))
        }
        return out
    }

    private static func collect(_ folder: URL, prefix: [String], into out: inout [Entry]) {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey]
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [])
        else { return }
        for child in children {
            let name = child.lastPathComponent
            let values = try? child.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                if prefix.count < 64 {
                    collect(child, prefix: prefix + [name], into: &out)
                }
            } else if values?.isRegularFile == true {
                out.append(Entry(url: child, rel: (prefix + [name]).joined(separator: "/")))
            }
        }
    }
}
