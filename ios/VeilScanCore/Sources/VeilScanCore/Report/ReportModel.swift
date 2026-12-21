import Foundation

/// Which report a JSON document holds.
public enum ReportKind: String, Sendable {
    case scan
    case batch
    case decode
    case hunt
    case caseReport
}

public struct DetectorSummary: Identifiable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var tier: String
    public var score: Double
    public var confidence: Double
    public var explanation: String
    public var skipped: Bool
}

public struct ScanSummary: Sendable, Equatable {
    public var present: Bool
    public var score: Double
    public var threshold: Double
    public var confidence: Double
    public var uncertainty: Double
    public var familyHint: String
    public var explanation: String
    public var active: Int
    public var skipped: Int
    public var detectors: [DetectorSummary]

    /// Detectors that ran, strongest first.
    public var ranked: [DetectorSummary] {
        detectors.filter { !$0.skipped }.sorted { $0.score > $1.score }
    }

    public var skippedDetectors: [DetectorSummary] {
        detectors.filter(\.skipped)
    }
}

public struct BatchRowSummary: Identifiable, Sendable, Equatable {
    public var id: String
    public var path: String
    public var name: String
    public var present: Bool
    public var score: Double
    public var confidence: Double
    public var uncertainty: Double
    public var policy: String
    public var error: String?
}

public struct DecodeCandidateSummary: Identifiable, Sendable, Equatable {
    public var id: String
    public var layout: String
    public var text: String
    public var score: Double
    public var family: String
    public var framed: Bool
}

public struct DecodeSummary: Sendable, Equatable {
    public var found: Bool
    public var family: String
    public var text: String?
    public var layout: String?
    public var confidence: Double
    public var kind: String
    public var notes: [String]
    public var hotspots: [String]
    public var candidates: [DecodeCandidateSummary]
}

public struct FindingSummary: Identifiable, Sendable, Equatable {
    public var id: String
    public var tier: String
    public var family: String
    public var method: String
    public var text: String?
    public var confidence: Double
    public var evidence: String
    public var flagHit: Bool

    public var isHit: Bool { tier != "info" }
}

public struct BudgetSummary: Sendable, Equatable {
    public struct Pair: Sendable, Equatable, Identifiable {
        public var name: String
        public var value: String
        public var id: String { name + "=" + value }
    }

    public var limits: [Pair]
    public var skipped: [Pair]
    public var spent: [Pair]
}

public struct HuntSummary: Sendable, Equatable {
    public var status: String
    public var summary: String
    public var complete: Bool
    public var hitCount: Int
    public var infoCount: Int
    public var flagCount: Int
    public var flags: [String]
    public var elapsedMs: Double
    public var notes: [String]
    public var kind: String
    public var size: Int
    public var findings: [FindingSummary]
    public var budget: BudgetSummary?
}

public struct CaseFileSummary: Identifiable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var rel: String
    public var status: String
    public var summary: String
    public var hitCount: Int
    public var infoCount: Int
    public var flags: [String]
    public var complete: Bool
    public var kind: String
    public var size: Int?
    public var reason: String?
    public var error: String?
    public var duplicateOf: String?
}

public struct CaseSummary: Sendable, Equatable {
    public var status: String
    public var summary: String
    public var complete: Bool
    public var fileCount: Int
    public var seenCount: Int
    public var skippedCount: Int
    public var failedCount: Int
    public var duplicateCount: Int
    public var flags: [String]
    public var elapsedMs: Double
    public var notes: [String]
    public var files: [CaseFileSummary]
    public var budget: BudgetSummary?
}

/// One finished run: the JSON report and the fields a screen shows from it.
public struct ReportDocument: Sendable, Equatable {
    public var kind: ReportKind
    public var notice: String?
    public var json: JSONValue
    public var scan: ScanSummary?
    public var batch: [BatchRowSummary]
    public var decode: DecodeSummary?
    public var hunt: HuntSummary?
    public var caseBody: CaseSummary?

    /// The report as text, formatted like the command line prints it.
    public var jsonText: String {
        json.serialized(indent: 2, ensureASCII: false) + "\n"
    }
}

public struct ReportError: Error, LocalizedError, Equatable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

extension ReportDocument {
    public init(kind: ReportKind, json: JSONValue, notice: String? = nil) throws {
        self.kind = kind
        self.notice = notice
        self.json = json
        self.batch = []
        switch kind {
        case .scan:
            guard let object = json.objectValue else { throw ReportError("Scan did not return a JSON object.") }
            self.scan = try ScanSummary(object)
        case .batch:
            guard let rows = json.arrayValue else { throw ReportError("Batch scan did not return a JSON list.") }
            self.batch = rows.compactMap(\.objectValue).enumerated().map { BatchRowSummary($1, index: $0) }
        case .decode:
            guard let object = json.objectValue else { throw ReportError("Decode did not return a JSON object.") }
            self.decode = DecodeSummary(object)
        case .hunt:
            guard let object = json.objectValue else { throw ReportError("Hunt did not return a JSON object.") }
            self.hunt = HuntSummary(object)
        case .caseReport:
            guard let object = json.objectValue else { throw ReportError("Case did not return a JSON object.") }
            self.caseBody = CaseSummary(object)
        }
    }
}

extension JSONObject {
    func string(_ key: String) -> String? { self[key]?.stringValue }
    func bool(_ key: String) -> Bool? { self[key]?.boolValue }
    func double(_ key: String) -> Double? { self[key]?.doubleValue }
    func int(_ key: String) -> Int? { self[key]?.intValue ?? self[key]?.doubleValue.map { Int($0) } }
    func object(_ key: String) -> JSONObject? { self[key]?.objectValue }
    func objects(_ key: String) -> [JSONObject] { self[key]?.arrayValue?.compactMap(\.objectValue) ?? [] }
    func strings(_ key: String) -> [String] { self[key]?.arrayValue?.compactMap(\.stringValue) ?? [] }
}

extension ScanSummary {
    init(_ object: JSONObject) throws {
        guard let present = object.bool("present"), let score = object.double("score") else {
            throw ReportError("Scan JSON is missing present or score.")
        }
        let detectors = object.objects("detectors").enumerated().map { index, row in
            DetectorSummary(
                id: "\(index)-\(row.string("detector") ?? "detector")",
                name: row.string("detector") ?? "detector",
                tier: row.string("tier") ?? "",
                score: row.double("score") ?? 0,
                confidence: row.double("confidence") ?? 0,
                explanation: row.string("explanation") ?? "",
                skipped: row.bool("skipped") ?? false
            )
        }
        self.init(
            present: present,
            score: score,
            threshold: object.double("threshold") ?? 0,
            confidence: object.double("confidence") ?? 0,
            uncertainty: object.double("uncertainty") ?? 0,
            familyHint: object.string("family_hint") ?? "none",
            explanation: object.string("explanation") ?? "",
            active: object.int("active") ?? 0,
            skipped: object.int("skipped") ?? 0,
            detectors: detectors
        )
    }
}

extension BatchRowSummary {
    init(_ object: JSONObject, index: Int) {
        let path = object.string("path") ?? ""
        let name = path.split(separator: "/").last.map(String.init) ?? path
        self.init(
            id: "\(index)-\(path)",
            path: path,
            name: name.isEmpty ? "image \(index + 1)" : name,
            present: object.bool("present") ?? false,
            score: object.double("score") ?? 0,
            confidence: object.double("confidence") ?? 0,
            uncertainty: object.double("uncertainty") ?? 0,
            policy: object.string("policy") ?? "",
            error: object.string("error")
        )
    }
}

extension DecodeSummary {
    init(_ object: JSONObject) {
        let hotspots = object.objects("hotspots").map { spot -> String in
            let x = spot.int("x") ?? 0
            let y = spot.int("y") ?? 0
            let w = spot.int("w") ?? 0
            let h = spot.int("h") ?? 0
            return "x=\(x) y=\(y) \(w)x\(h)  corr \(ReportFormat.number(spot.double("corr") ?? 0))"
        }
        let candidates = object.objects("candidates").enumerated().map { index, row in
            DecodeCandidateSummary(
                id: "\(index)-\(row.string("layout") ?? "")",
                layout: row.string("layout") ?? "",
                text: row.string("text") ?? "",
                score: row.double("score") ?? 0,
                family: row.string("family") ?? "",
                framed: row.bool("framed") ?? false
            )
        }
        self.init(
            found: object.bool("found") ?? false,
            family: object.string("family") ?? "none",
            text: object.string("text"),
            layout: object.string("layout"),
            confidence: object.double("confidence") ?? 0,
            kind: object.string("kind") ?? "",
            notes: object.strings("notes"),
            hotspots: hotspots,
            candidates: candidates
        )
    }
}

extension HuntSummary {
    init(_ object: JSONObject) {
        let findings = object.objects("findings").enumerated().map { index, row in
            FindingSummary(
                id: row.string("id") ?? "f\(index + 1)",
                tier: row.string("tier") ?? "hit",
                family: row.string("family") ?? "",
                method: row.string("method") ?? "",
                text: row.string("text"),
                confidence: row.double("confidence") ?? 0,
                evidence: row.string("evidence") ?? "",
                flagHit: row.bool("flag_hit") ?? false
            )
        }
        // Hits first; the engine's own order is kept inside each tier.
        let ordered = findings.filter(\.isHit) + findings.filter { !$0.isHit }
        self.init(
            status: object.string("status") ?? "empty",
            summary: object.string("summary") ?? "",
            complete: object.bool("complete") ?? true,
            hitCount: object.int("hit_count") ?? ordered.filter(\.isHit).count,
            infoCount: object.int("info_count") ?? ordered.filter { !$0.isHit }.count,
            flagCount: object.int("flag_count") ?? object.strings("flags").count,
            flags: object.strings("flags"),
            elapsedMs: object.double("elapsed_ms") ?? 0,
            notes: object.strings("notes"),
            kind: object.string("kind") ?? "",
            size: object.int("size") ?? 0,
            findings: ordered,
            budget: BudgetSummary(object.object("budget"))
        )
    }
}

extension CaseSummary {
    init(_ object: JSONObject) {
        let files = object.objects("files").enumerated().map { index, row -> CaseFileSummary in
            let rel = row.string("rel") ?? row.string("name") ?? "file-\(index)"
            return CaseFileSummary(
                id: "\(index)-\(rel)",
                name: row.string("name") ?? rel.split(separator: "/").last.map(String.init) ?? rel,
                rel: rel,
                status: row.string("status") ?? "",
                summary: row.string("summary") ?? "",
                hitCount: row.int("hit_count") ?? 0,
                infoCount: row.int("info_count") ?? 0,
                flags: row.strings("flags"),
                complete: row.bool("complete") ?? true,
                kind: row.string("kind") ?? "",
                size: row.int("size"),
                reason: row.string("reason"),
                error: row.string("error"),
                duplicateOf: row.string("duplicate_of")
            )
        }
        self.init(
            status: object.string("status") ?? "empty",
            summary: object.string("summary") ?? "",
            complete: object.bool("complete") ?? true,
            fileCount: object.int("file_count") ?? 0,
            seenCount: object.int("seen_count") ?? files.count,
            skippedCount: object.int("skipped_count") ?? 0,
            failedCount: object.int("failed_count") ?? 0,
            duplicateCount: object.int("duplicate_count") ?? 0,
            flags: object.strings("flags"),
            elapsedMs: object.double("elapsed_ms") ?? 0,
            notes: object.strings("notes"),
            files: files,
            budget: BudgetSummary(object.object("budget"))
        )
    }
}

extension BudgetSummary {
    init?(_ object: JSONObject?) {
        guard let object, !object.isEmpty else { return nil }
        // A hunt nests limits / spent / skipped. A case stores its caps at the top level.
        if object["limits"] != nil || object["spent"] != nil || object["skipped"] != nil {
            let skipped = object.objects("skipped").map { row in
                Pair(name: row.string("what") ?? "step", value: row.string("why") ?? "")
            }
            self.init(
                limits: Self.pairs(object.object("limits")),
                skipped: skipped,
                spent: Self.pairs(object.object("spent"))
            )
            return
        }
        self.init(limits: Self.pairs(object), skipped: [], spent: [])
    }

    private static func pairs(_ object: JSONObject?) -> [Pair] {
        guard let object else { return [] }
        return object.pairs.map { key, value in
            switch value {
            case .null: return Pair(name: key, value: "none")
            case .string(let text): return Pair(name: key, value: text)
            case .bool(let flag): return Pair(name: key, value: flag ? "yes" : "no")
            default: return Pair(name: key, value: value.serialized(indent: nil))
            }
        }
    }
}

/// Number formats shared by every results screen.
public enum ReportFormat {
    public static func number(_ value: Double) -> String {
        PyFormat.fixed(value, 3)
    }

    public static func elapsed(_ seconds: Double) -> String {
        if seconds < 60 {
            return PyFormat.fixed(seconds, 1) + " s"
        }
        let total = Int(seconds)
        let rest = total % 60
        return "\(total / 60):\(rest < 10 ? "0" : "")\(rest)"
    }

    public static func milliseconds(_ value: Double) -> String {
        if value < 1000 {
            return PyFormat.fixed(value, 0) + " ms"
        }
        return PyFormat.fixed(value / 1000, 2) + " s"
    }

    public static func bytes(_ count: Int) -> String {
        if count < 1024 { return "\(count) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(count) / 1024
        var unit = 0
        while value >= 1024 && unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return PyFormat.fixed(value, value < 10 ? 1 : 0) + " " + units[unit]
    }

    /// Title a screen shows for a hunt or case status.
    public static func statusTitle(_ status: String) -> String {
        switch status {
        case "flags": return "Flags"
        case "findings": return "Findings"
        case "empty": return "Empty"
        case "skipped": return "Skipped"
        case "failed": return "Failed"
        default:
            guard let first = status.first else { return "Result" }
            return first.uppercased() + status.dropFirst()
        }
    }
}
