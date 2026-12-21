import Foundation

/// One affine map in logit space: sigmoid(a * logit(score) + b).
public struct AffineMap: Equatable, Sendable {
    public var a: Double
    public var b: Double

    public init(a: Double = 1.0, b: Double = 0.0) {
        self.a = a
        self.b = b
    }
}

/// Port of the applying half of `veilscan.calibrate`. Mirrors `configs/calibration.json`.
public struct Calibration: Equatable, Sendable {
    /// Per-detector maps. A detector without one keeps its score.
    public var detectors: [String: AffineMap]
    /// Map for the fused score. Nil keeps the fused score.
    public var ensemble: AffineMap?

    public init(detectors: [String: AffineMap] = [:], ensemble: AffineMap? = AffineMap()) {
        self.detectors = detectors
        self.ensemble = ensemble
    }

    /// `configs/calibration.json`: no per-detector maps, a = 1 and b = 0 for the ensemble.
    /// The ensemble map is still applied, so the fused score is clipped to 1e-4...1 - 1e-4
    /// on its way through the logit.
    public static let identity = Calibration()

    public static func logit(_ p: Double) -> Double {
        let x = NP.clip(p, 1e-4, 1.0 - 1e-4)
        return log(x / (1.0 - x))
    }

    public static func sigmoid(_ z: Double) -> Double {
        let c = NP.clip(z, -30.0, 30.0)
        return 1.0 / (1.0 + exp(-c))
    }

    /// Port of `apply_affine`.
    public static func applyAffine(_ params: AffineMap?, _ score: Double) -> Double {
        guard let params else { return NP.clip(score, 0.0, 1.0) }
        return NP.clip(sigmoid(params.a * logit(score) + params.b), 0.0, 1.0)
    }
}
