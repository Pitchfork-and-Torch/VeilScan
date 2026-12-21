/// One channel of real samples, row-major.
public struct Plane: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var data: [Double]

    public init(width: Int, height: Int, data: [Double]) {
        precondition(data.count == width * height, "plane size mismatch")
        self.width = width
        self.height = height
        self.data = data
    }

    public init(width: Int, height: Int, fill: Double = 0) {
        self.init(width: width, height: height, data: [Double](repeating: fill, count: width * height))
    }

    @inlinable
    public subscript(y: Int, x: Int) -> Double {
        get { data[y * width + x] }
        set { data[y * width + x] = newValue }
    }
}

public enum ScanSchema {
    public static let version = 5
    /// Detector tiers in run order.
    public static let tiers = ["fast", "frequency", "residual", "deep", "blackbox", "foundation"]
}

/// Port of `veilscan.types.DetectionResult`.
public struct DetectionResult: Sendable {
    public var detector: String
    public var score: Double
    public var confidence: Double
    public var explanation: String
    public var heatmap: Plane?
    public var extras: JSONObject
    public var skipped: Bool
    public var tier: String

    public init(
        detector: String, score: Double, confidence: Double, explanation: String, heatmap: Plane? = nil,
        extras: JSONObject = JSONObject(), skipped: Bool = false, tier: String = "fast"
    ) {
        self.detector = detector
        self.score = score
        self.confidence = confidence
        self.explanation = explanation
        self.heatmap = heatmap
        self.extras = extras
        self.skipped = skipped
        self.tier = tier
    }

    /// Clip score and confidence to 0...1. A NaN stays NaN, as `np.clip` leaves it.
    public func clamped() -> DetectionResult {
        var r = self
        r.score = r.score.isNaN ? r.score : min(1.0, max(0.0, r.score))
        r.confidence = r.confidence.isNaN ? r.confidence : min(1.0, max(0.0, r.confidence))
        return r
    }

    public func toJSON() -> JSONValue {
        var d = JSONObject()
        d["detector"] = .string(detector)
        d["score"] = .double(PyFormat.round(score, 6))
        d["confidence"] = .double(PyFormat.round(confidence, 6))
        d["explanation"] = .string(explanation)
        d["extras"] = .object(extras)
        d["skipped"] = .bool(skipped)
        d["tier"] = .string(tier)
        d["has_heatmap"] = .bool(heatmap != nil)
        return .object(d)
    }
}

/// Port of `veilscan.types.AnalyzeContext`.
public struct AnalyzeContext: Sendable {
    /// Clean reference images for the black-box detector. None on device.
    public var referenceImages: [Raster]?

    public init(referenceImages: [Raster]? = nil) {
        self.referenceImages = referenceImages
    }
}

/// Port of `veilscan.detectors.base.BaseDetector`.
public protocol Detector: Sendable {
    var name: String { get }
    var tier: String { get }
    /// `image` is RGB, 8 bits per channel.
    func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult
}

extension Detector {
    public func skip(_ reason: String) -> DetectionResult {
        DetectionResult(
            detector: name, score: 0.0, confidence: 0.0, explanation: reason, skipped: true, tier: tier)
    }
}
