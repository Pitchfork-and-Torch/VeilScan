/// Hunt findings. Port of `veilscan.hunt.types`.
public enum HuntSchema {
    public static let version = 3
    public static let tierHit = "hit"
    public static let tierInfo = "info"
}

public struct HuntFinding: Sendable {
    public var family: String
    public var method: String
    public var confidence: Double
    public var evidence: String
    public var text: String?
    public var artifactName: String?
    public var offset: Int?
    public var length: Int?
    public var flagHit: Bool
    public var extra: JSONObject
    // Schema 3. Set by HuntContext.emit.
    public var id: String = ""
    public var parent: String?
    public var chain: [String] = []
    public var depth: Int = 0
    public var tier: String = ""

    public init(
        family: String, method: String, confidence: Double, evidence: String, text: String? = nil,
        artifactName: String? = nil, offset: Int? = nil, length: Int? = nil, flagHit: Bool = false,
        extra: JSONObject = JSONObject()
    ) {
        self.family = family
        self.method = method
        self.confidence = confidence
        self.evidence = evidence
        self.text = text
        self.artifactName = artifactName
        self.offset = offset
        self.length = length
        self.flagHit = flagHit
        self.extra = extra
    }

    public func toJSON() -> JSONValue {
        var d = JSONObject()
        d["family"] = .string(family)
        d["method"] = .string(method)
        d["confidence"] = .double(PyFormat.round(confidence, 6))
        d["evidence"] = .string(evidence)
        d["flag_hit"] = .bool(flagHit)
        if let text {
            d["text"] = .string(text.pyLen <= 4096 ? text : text.pyPrefix(4095) + "...")
        }
        if let artifactName, !artifactName.isEmpty { d["artifact_name"] = .string(artifactName) }
        if let offset { d["offset"] = .int(offset) }
        if let length { d["length"] = .int(length) }
        if !extra.isEmpty { d["extra"] = .object(extra) }
        d["id"] = .string(id)
        if let parent, !parent.isEmpty { d["parent"] = .string(parent) }
        d["chain"] = JSONValue(chain)
        d["depth"] = .int(depth)
        d["tier"] = .string(tier.isEmpty ? HuntSchema.tierHit : tier)
        return .object(d)
    }
}

public struct HuntResult: Sendable {
    public var schemaVersion = HuntSchema.version
    public var path: String?
    public var sha256 = ""
    public var kind = "unknown"
    public var size = 0
    public var elapsedMs = 0.0
    public var findings: [HuntFinding] = []
    public var flags: [String] = []
    public var notes: [String] = []
    public var artifacts: [String] = []
    public var complete = true
    public var budget = JSONObject()

    public init() {}

    public func hits() -> [HuntFinding] {
        findings.filter { ($0.tier.isEmpty ? HuntSchema.tierHit : $0.tier) != HuntSchema.tierInfo }
    }

    public func infos() -> [HuntFinding] {
        findings.filter { $0.tier == HuntSchema.tierInfo }
    }

    /// flags, findings, or empty. Info-tier findings (standard segments) do not count.
    public func status() -> String {
        if !flags.isEmpty { return "flags" }
        if !hits().isEmpty { return "findings" }
        return "empty"
    }

    public func summary() -> String {
        let nF = flags.count
        let nH = hits().count
        if nF > 0 {
            return nF == 1 ? "1 flag  \(flags[0])" : "\(nF) flags  \(flags[0])"
        }
        if nH > 0 { return "\(nH) findings  no FLAG{}" }
        return "no flags  no extract hits"
    }

    public func toJSON() -> JSONValue {
        var d = JSONObject()
        d["schema_version"] = .int(schemaVersion)
        d["path"] = JSONValue(path)
        d["sha256"] = .string(sha256)
        d["kind"] = .string(kind)
        d["size"] = .int(size)
        d["elapsed_ms"] = .double(PyFormat.round(elapsedMs, 1))
        d["status"] = .string(status())
        d["summary"] = .string(summary())
        d["complete"] = .bool(complete)
        d["flag_count"] = .int(flags.count)
        d["finding_count"] = .int(findings.count)
        d["hit_count"] = .int(hits().count)
        d["info_count"] = .int(infos().count)
        d["flags"] = JSONValue(flags)
        d["notes"] = JSONValue(notes)
        d["artifacts"] = JSONValue(artifacts)
        d["budget"] = .object(budget)
        d["findings"] = .array(findings.map { $0.toJSON() })
        return .object(d)
    }
}
