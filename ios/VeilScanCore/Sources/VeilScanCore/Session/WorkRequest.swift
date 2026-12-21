import Foundation

/// The four things the app does. They match the `scan`, `decode`, `hunt`, and `case` commands.
public enum WorkMode: String, CaseIterable, Identifiable, Sendable {
    case scan
    case decode
    case hunt
    case casework

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .scan: return "Scan"
        case .decode: return "Decode"
        case .hunt: return "Hunt"
        case .casework: return "Case"
        }
    }

    public var blurb: String {
        switch self {
        case .scan:
            return "Does this image contain an invisible watermark? Several images are scanned as a batch."
        case .decode:
            return "Recover keyless plaintext from LSB, bit-plane QR, JSteg, PNG text, or a JPEG comment."
        case .hunt:
            return "Extract hidden text, files, and metadata. A cap stops the work and is named."
        case .casework:
            return "Hunt every file in a folder. A single file is hunted, and the report says so."
        }
    }
}

/// Which detectors a scan runs. Same meaning as `--tier`.
public enum ScanTier: String, CaseIterable, Identifiable, Sendable {
    case all
    case fast
    case frequency

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "All"
        case .fast: return "Fast"
        case .frequency: return "Frequency"
        }
    }

    public var blurb: String {
        switch self {
        case .all: return "Every detector, including the two neural ones."
        case .fast: return "Spatial statistics only. Quickest."
        case .frequency: return "Spatial and frequency detectors."
        }
    }
}

/// One picked input: bytes already in memory, a file, or a folder.
public struct WorkItem: Sendable {
    public enum Source: Sendable {
        case bytes([UInt8])
        case file(URL)
        case folder(URL)
    }

    public var name: String
    public var source: Source

    public init(name: String, source: Source) {
        self.name = name
        self.source = source
    }

    public var isFolder: Bool {
        if case .folder = source { return true }
        return false
    }

    /// The whole input. A folder has no bytes.
    public func load() throws -> [UInt8] {
        switch source {
        case .bytes(let bytes):
            return bytes
        case .file(let url):
            do {
                return [UInt8](try Data(contentsOf: url, options: .mappedIfSafe))
            } catch {
                throw WorkError("Could not read \(name). \(error.localizedDescription)")
            }
        case .folder:
            throw WorkError("\(name) is a folder.")
        }
    }
}

public struct WorkRequest: Sendable {
    public var mode: WorkMode
    public var items: [WorkItem]
    public var tier: ScanTier
    public var deep: Bool
    /// Wall-clock cap per file in milliseconds. Nil keeps the engine default.
    public var budgetMs: Int?
    public var includeText: Bool
    public var models: DeepModels
    public var passphrase: String

    public init(
        mode: WorkMode, items: [WorkItem], tier: ScanTier = .all, deep: Bool = false, budgetMs: Int? = nil,
        includeText: Bool = false, models: DeepModels = .none, passphrase: String = ""
    ) {
        self.mode = mode
        self.items = items
        self.tier = tier
        self.deep = deep
        self.budgetMs = budgetMs
        self.includeText = includeText
        self.models = models
        self.passphrase = passphrase
    }
}

public struct WorkError: Error, LocalizedError, Equatable {
    public var message: String
    public var cancelled: Bool

    public init(_ message: String, cancelled: Bool = false) {
        self.message = message
        self.cancelled = cancelled
    }

    public static let wasCancelled = WorkError("Cancelled.", cancelled: true)

    public var errorDescription: String? { message }
}

extension WorkRequest {
    /// Budget text from a form field: blank means the default, otherwise a positive whole number.
    public static func parseBudget(_ text: String) throws -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return nil }
        guard let value = Int(trimmed), value > 0 else {
            throw WorkError("Budget must be a positive number of milliseconds, or left blank for the default.")
        }
        return value
    }

    /// Suggested file name for the exported report.
    public func exportName() -> String {
        var stem = items.count == 1 ? items[0].name : "veilscan"
        if stem.isEmpty { stem = "veilscan" }
        switch mode {
        case .scan: return "\(stem)-scan.json"
        case .decode: return "\(stem)-decode.json"
        case .hunt: return "\(stem)-hunt.json"
        case .casework: return "\(stem)-case.json"
        }
    }
}
