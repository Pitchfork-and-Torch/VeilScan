// Result types of `veilscan.decode`.

/// A pixel rectangle: x, y, width, height.
public struct DecodeBox: Equatable, Hashable, Sendable {
    public var x: Int
    public var y: Int
    public var w: Int
    public var h: Int

    public init(x: Int, y: Int, w: Int, h: Int) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
}

/// One recovered text with where it came from and how plausible it is.
public struct DecodeCandidate: Equatable, Sendable {
    public var layout: String
    public var text: String
    public var score: Double
    public var framed: Bool
    /// "container", "lsb", "qr", or "jsteg".
    public var family: String
    public var bbox: DecodeBox?

    public init(layout: String, text: String, score: Double, framed: Bool, family: String, bbox: DecodeBox? = nil) {
        self.layout = layout
        self.text = text
        self.score = score
        self.framed = framed
        self.family = family
        self.bbox = bbox
    }

    public func toJSON() -> JSONValue {
        var o = JSONObject()
        o["layout"] = .string(layout)
        o["text"] = .string(DecodeResult.clip(text, 512))
        o["score"] = .double(PyFormat.round(score, 6))
        o["framed"] = .bool(framed)
        o["family"] = .string(family)
        if let bbox {
            o["bbox"] = .array([.int(bbox.x), .int(bbox.y), .int(bbox.w), .int(bbox.h)])
        }
        return .object(o)
    }
}

/// Outcome of a keyless decode. Not a universal watermark decoder and not a stripper.
public struct DecodeResult: Sendable {
    public static let schemaVersion = 1

    public var found: Bool
    /// "container", "lsb", "qr", "jsteg", or "none".
    public var family: String
    public var text: String?
    public var layout: String?
    public var confidence: Double
    /// Accepted candidates, best first, at most five.
    public var candidates: [DecodeCandidate]
    public var notes: [String]
    public var kind: String
    public var hotspots: [Hotspot]

    public init(
        found: Bool, family: String, text: String?, layout: String?, confidence: Double,
        candidates: [DecodeCandidate] = [], notes: [String] = [], kind: String = "unknown",
        hotspots: [Hotspot] = []
    ) {
        self.found = found
        self.family = family
        self.text = text
        self.layout = layout
        self.confidence = confidence
        self.candidates = candidates
        self.notes = notes
        self.kind = kind
        self.hotspots = hotspots
    }

    /// The report the reference command prints with `--json`.
    public func toJSON() -> JSONValue {
        var o = JSONObject()
        o["schema_version"] = .int(DecodeResult.schemaVersion)
        o["found"] = .bool(found)
        o["family"] = .string(family)
        o["text"] = JSONValue(text)
        o["layout"] = JSONValue(layout)
        o["confidence"] = .double(PyFormat.round(confidence, 6))
        o["kind"] = .string(kind)
        o["notes"] = JSONValue(notes)
        o["hotspots"] = .array(hotspots.prefix(8).map { $0.toJSON() })
        o["candidates"] = .array(candidates.prefix(5).map { $0.toJSON() })
        return .object(o)
    }

    /// Text longer than `n` code points is cut to `n - 1` and gets three dots appended.
    static func clip(_ text: String, _ n: Int) -> String {
        if text.pyLen <= n { return text }
        return text.pyPrefix(n - 1) + "..."
    }
}
