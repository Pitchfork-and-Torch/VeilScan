import Foundation

struct DetectorRow: Identifiable {
    var id: String
    var name: String
    var tier: String
    var score: Double
    var confidence: Double
    var explanation: String
    var skipped: Bool
}

struct ScanBody {
    var present: Bool
    var score: Double
    var threshold: Double
    var confidence: Double
    var uncertainty: Double
    var familyHint: String
    var explanation: String
    var active: Int
    var skipped: Int
    var detectors: [DetectorRow]
}

struct BatchRow: Identifiable {
    var id: String
    var path: String
    var name: String
    var present: Bool
    var score: Double
    var confidence: Double
    var uncertainty: Double
    var policy: String
}

struct DecodeCandidate: Identifiable {
    var id: String
    var layout: String
    var text: String
    var score: Double
    var family: String
    var framed: Bool
}

struct HotspotRect: Identifiable {
    var id: String
    var x: Int
    var y: Int
    var w: Int
    var h: Int
    var corr: Double

    var label: String {
        "x=\(x) y=\(y) \(w)x\(h)  corr \(Format.number(corr))"
    }
}

struct DecodeBody {
    var found: Bool
    var family: String
    var text: String?
    var layout: String?
    var confidence: Double
    var kind: String
    var notes: [String]
    var hotspots: [HotspotRect]
    var candidates: [DecodeCandidate]
}

struct Finding: Identifiable {
    var id: String
    var tier: String
    var family: String
    var method: String
    var text: String?
    var confidence: Double
    var evidence: String
    var flagHit: Bool
}

struct BudgetView {
    var limits: [(String, String)]
    var skipped: [(String, String)]
    var spent: String
}

struct HuntBody {
    var status: String
    var summary: String
    var complete: Bool
    var hitCount: Int
    var infoCount: Int
    var flagCount: Int
    var flags: [String]
    var elapsedMs: Double
    var notes: [String]
    var kind: String
    var size: Int
    var findings: [Finding]
    var budget: BudgetView?
}

struct CaseFile: Identifiable {
    var id: String
    var name: String
    var rel: String
    var status: String
    var summary: String
    var hitCount: Int
    var infoCount: Int
    var flags: [String]
    var complete: Bool
    var kind: String
    var sizeText: String
    var reason: String?
    var error: String?
    var duplicateOf: String?
}

struct CaseBody {
    var status: String
    var summary: String
    var complete: Bool
    var fileCount: Int
    var seenCount: Int
    var skippedCount: Int
    var failedCount: Int
    var duplicateCount: Int
    var flags: [String]
    var elapsedMs: Double
    var notes: [String]
    var files: [CaseFile]
    var budget: BudgetView?
}

struct ReportDocument {
    var kind: ReportKind
    var notice: String?
    var scan: ScanBody?
    var batch: [BatchRow]
    var decode: DecodeBody?
    var hunt: HuntBody?
    var caseBody: CaseBody?
}

enum ReportParseError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

extension ReportDocument {
    static func parse(stdout: String, kind: ReportKind, notice: String?) throws -> ReportDocument {
        let value = try JSONParsing.value(from: stdout)
        switch kind {
        case .scan:
            guard let object = value as? [String: Any] else {
                throw ReportParseError.message("Scan did not return a JSON object.")
            }
            return ReportDocument(kind: .scan, notice: notice, scan: try ScanBody(object), batch: [], decode: nil, hunt: nil, caseBody: nil)
        case .batch:
            guard let rows = value as? [[String: Any]] else {
                throw ReportParseError.message("Batch scan did not return a JSON list.")
            }
            return ReportDocument(kind: .batch, notice: notice, scan: nil, batch: rows.map(BatchRow.init), decode: nil, hunt: nil, caseBody: nil)
        case .decode:
            guard let object = value as? [String: Any] else {
                throw ReportParseError.message("Decode did not return a JSON object.")
            }
            return ReportDocument(kind: .decode, notice: notice, scan: nil, batch: [], decode: DecodeBody(object), hunt: nil, caseBody: nil)
        case .hunt:
            guard let object = value as? [String: Any] else {
                throw ReportParseError.message("Hunt did not return a JSON object.")
            }
            return ReportDocument(kind: .hunt, notice: notice, scan: nil, batch: [], decode: nil, hunt: HuntBody(object), caseBody: nil)
        case .caseReport:
            guard let object = value as? [String: Any] else {
                throw ReportParseError.message("Case did not return a JSON object.")
            }
            return ReportDocument(kind: .caseReport, notice: notice, scan: nil, batch: [], decode: nil, hunt: nil, caseBody: CaseBody(object))
        }
    }
}

extension ScanBody {
    init(_ object: [String: Any]) throws {
        guard object.bool("present") != nil, object.double("score") != nil else {
            throw ReportParseError.message("Scan JSON is missing present or score.")
        }
        let detectors = object.dictionaries("detectors").enumerated().map { index, row in
            DetectorRow(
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
            present: object.bool("present") ?? false,
            score: object.double("score") ?? 0,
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

extension BatchRow {
    init(_ object: [String: Any]) {
        let path = object.string("path") ?? ""
        self.init(
            id: path.isEmpty ? UUID().uuidString : path,
            path: path,
            name: URL(fileURLWithPath: path).lastPathComponent,
            present: object.bool("present") ?? false,
            score: object.double("score") ?? 0,
            confidence: object.double("confidence") ?? 0,
            uncertainty: object.double("uncertainty") ?? 0,
            policy: object.string("policy") ?? ""
        )
    }
}

extension DecodeBody {
    init(_ object: [String: Any]) {
        let hotspots: [HotspotRect] = object.dictionaries("hotspots").enumerated().map { index, spot in
            let x = spot.int("x") ?? 0
            let y = spot.int("y") ?? 0
            return HotspotRect(
                id: "\(index)-\(x)-\(y)",
                x: x,
                y: y,
                w: spot.int("w") ?? 0,
                h: spot.int("h") ?? 0,
                corr: spot.double("corr") ?? 0
            )
        }
        let candidates = object.dictionaries("candidates").enumerated().map { index, row in
            DecodeCandidate(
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

extension HuntBody {
    init(_ object: [String: Any]) {
        let findings = object.dictionaries("findings").enumerated().map { index, row in
            Finding(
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
        let ordered = findings.sorted { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier == "hit" }
            return lhs.id < rhs.id
        }
        self.init(
            status: object.string("status") ?? "empty",
            summary: object.string("summary") ?? "",
            complete: object.bool("complete") ?? true,
            hitCount: object.int("hit_count") ?? ordered.filter { $0.tier != "info" }.count,
            infoCount: object.int("info_count") ?? ordered.filter { $0.tier == "info" }.count,
            flagCount: object.int("flag_count") ?? object.strings("flags").count,
            flags: object.strings("flags"),
            elapsedMs: object.double("elapsed_ms") ?? 0,
            notes: object.strings("notes"),
            kind: object.string("kind") ?? "",
            size: object.int("size") ?? 0,
            findings: ordered,
            budget: BudgetView(object.dictionary("budget"))
        )
    }
}

extension CaseBody {
    init(_ object: [String: Any]) {
        let files = object.dictionaries("files").enumerated().map { index, row -> CaseFile in
            let rel = row.string("rel") ?? row.string("name") ?? "file-\(index)"
            let size = row.int("size")
            return CaseFile(
                id: rel,
                name: row.string("name") ?? URL(fileURLWithPath: rel).lastPathComponent,
                rel: rel,
                status: row.string("status") ?? "",
                summary: row.string("summary") ?? "",
                hitCount: row.int("hit_count") ?? 0,
                infoCount: row.int("info_count") ?? 0,
                flags: row.strings("flags"),
                complete: row.bool("complete") ?? true,
                kind: row.string("kind") ?? "",
                sizeText: size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "",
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
            budget: BudgetView(object.dictionary("budget"))
        )
    }
}

extension BudgetView {
    init?(_ object: [String: Any]?) {
        guard let object, !object.isEmpty else { return nil }
        // Hunt nests limits / spent / skipped. Case stores the caps at the top level.
        if object["limits"] != nil || object["spent"] != nil || object["skipped"] != nil {
            let limits = Self.pairs(object.dictionary("limits"))
            let skipped: [(String, String)] = object.dictionaries("skipped").map { row in
                (row.string("what") ?? "step", row.string("why") ?? "")
            }
            var spentText = ""
            if let spent = object.dictionary("spent") {
                spentText = Self.pairs(spent).map { "\($0.0) \($0.1)" }.joined(separator: "  ")
            }
            self.init(limits: limits, skipped: skipped, spent: spentText)
            return
        }
        self.init(limits: Self.pairs(object), skipped: [], spent: "")
    }

    private static func pairs(_ object: [String: Any]?) -> [(String, String)] {
        guard let object else { return [] }
        return object.keys.sorted().map { key in
            let value = object[key]
            if value is NSNull || value == nil {
                return (key, "none")
            }
            if let number = value as? NSNumber {
                return (key, number.stringValue)
            }
            return (key, String(describing: value!))
        }
    }
}

enum JSONParsing {
    static func value(from text: String) throws -> Any {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = parse(trimmed) {
            return parsed
        }
        if let start = trimmed.firstIndex(where: { $0 == "{" || $0 == "[" }) {
            let slice = String(trimmed[start...])
            if let parsed = parse(slice) {
                return parsed
            }
        }
        let preview = trimmed.isEmpty ? "The command printed nothing." : String(trimmed.prefix(400))
        throw ReportParseError.message("VeilScan did not return JSON. \(preview)")
    }

    private static func parse(_ text: String) -> Any? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
}

extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) -> String? {
        switch self[key] {
        case let value as String:
            return value
        default:
            return nil
        }
    }

    func bool(_ key: String) -> Bool? {
        switch self[key] {
        case let value as Bool:
            return value
        case let value as NSNumber:
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                return value.boolValue
            }
            return nil
        default:
            return nil
        }
    }

    func double(_ key: String) -> Double? {
        switch self[key] {
        case let value as NSNumber:
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                return nil
            }
            return value.doubleValue
        default:
            return nil
        }
    }

    func int(_ key: String) -> Int? {
        guard let value = double(key) else { return nil }
        return Int(value)
    }

    func dictionary(_ key: String) -> [String: Any]? {
        self[key] as? [String: Any]
    }

    func dictionaries(_ key: String) -> [[String: Any]] {
        (self[key] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    }

    func strings(_ key: String) -> [String] {
        (self[key] as? [Any])?.compactMap { $0 as? String } ?? []
    }
}

enum Format {
    static func number(_ value: Double) -> String {
        String(format: "%.3f", value)
    }

    static func elapsed(_ seconds: TimeInterval) -> String {
        if seconds < 60 {
            return String(format: "%.1f s", seconds)
        }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func milliseconds(_ value: Double) -> String {
        if value < 1000 {
            return String(format: "%.0f ms", value)
        }
        return String(format: "%.2f s", value / 1000)
    }
}
