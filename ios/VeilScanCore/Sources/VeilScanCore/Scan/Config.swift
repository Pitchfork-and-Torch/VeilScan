/// Fusion mix. Port of `veilscan.ensemble.DEFAULT_MIX` plus the keys the engine adds to it.
public struct FusionConfig: Equatable, Sendable {
    /// "legacy" or "specialist_or".
    public var mode: String
    public var jpegFreqWeight: Double
    public var fullMean: Double
    public var okMean: Double
    public var topMean: Double
    public var peak: Double
    public var topK: Int
    /// "peak_ok" takes the spread of the peak-eligible heads; anything else takes all heads.
    public var uncertainty: String
    public var tLSB: Double
    public var tFreq: Double
    public var tClass: Double
    /// Set when a provisional or locked operating point is merged in.
    public var operatingPointID: String?
    /// Set by the engine per image.
    public var jpegLike: Bool

    public init(
        mode: String = "legacy", jpegFreqWeight: Double = 0.5, fullMean: Double = 0.20, okMean: Double = 0.20,
        topMean: Double = 0.20, peak: Double = 0.40, topK: Int = 3, uncertainty: String = "peak_ok",
        tLSB: Double = 0.50, tFreq: Double = 0.50, tClass: Double = 0.48, operatingPointID: String? = nil,
        jpegLike: Bool = false
    ) {
        self.mode = mode
        self.jpegFreqWeight = jpegFreqWeight
        self.fullMean = fullMean
        self.okMean = okMean
        self.topMean = topMean
        self.peak = peak
        self.topK = topK
        self.uncertainty = uncertainty
        self.tLSB = tLSB
        self.tFreq = tFreq
        self.tClass = tClass
        self.operatingPointID = operatingPointID
        self.jpegLike = jpegLike
    }
}

/// A calibrated operating point. Mirrors `configs/operating_point*.json`.
public struct OperatingPoint: Equatable, Sendable {
    public var id: String?
    /// "provisional" and "locked" take effect; any other status is ignored.
    public var status: String
    public var threshold: Double?
    public var tLSB: Double?
    public var tFreq: Double?
    public var tClass: Double?
    public var fprEst: Double?
    public var n: Int?
    public var fusionMode: String?

    public init(
        id: String?, status: String, threshold: Double?, tLSB: Double? = nil, tFreq: Double? = nil,
        tClass: Double? = nil, fprEst: Double? = nil, n: Int? = nil, fusionMode: String? = nil
    ) {
        self.id = id
        self.status = status
        self.threshold = threshold
        self.tLSB = tLSB
        self.tFreq = tFreq
        self.tClass = tClass
        self.fprEst = fprEst
        self.n = n
        self.fusionMode = fusionMode
    }

    var isActive: Bool { status == "provisional" || status == "locked" }

    /// `configs/operating_point.json`.
    public static let generator = OperatingPoint(
        id: "op-v0.4.0-locked-n50", status: "locked", threshold: 0.669729, tLSB: 0.229836, tFreq: 0.179105,
        tClass: 0.908002, fprEst: 0.05, n: 50, fusionMode: "legacy")

    /// `configs/operating_point.camera.json`.
    public static let camera = OperatingPoint(
        id: "op-v1.4.0-camera-locked-n50", status: "locked", threshold: 0.75553, tLSB: 0.345267, tFreq: 0.777408,
        tClass: 0.959054, fprEst: 0.05, n: 50, fusionMode: "legacy")
}

/// Port of `veilscan.config.VeilConfig` with the package defaults resolved: the values of
/// `configs/default.yaml` over the built-in defaults, plus the calibration and the two
/// operating points the engine loads from `configs/`. There is no file to read on device,
/// so the literal below is the configuration; a unit test checks it against `configs/`.
public struct VeilConfig: Sendable {
    public var threshold: Double
    public var tileSize: Int
    public var tileOverlap: Int
    public var device: String
    public var tier: String
    public var jpegQualityProbe: Int
    public var weights: [String: Double]
    /// Heads whose score may drive the peak term of the fusion.
    public var peakOK: [String]
    public var fusion: FusionConfig
    public var applyCalibration: Bool
    public var calibration: Calibration
    /// `operating_point_path`: nil in the file means the packaged generator operating point.
    public var operatingPoint: OperatingPoint?
    public var cameraOperatingPoint: OperatingPoint?

    public init(
        threshold: Double, tileSize: Int, tileOverlap: Int, device: String, tier: String, jpegQualityProbe: Int,
        weights: [String: Double], peakOK: [String], fusion: FusionConfig, applyCalibration: Bool,
        calibration: Calibration, operatingPoint: OperatingPoint?, cameraOperatingPoint: OperatingPoint?
    ) {
        self.threshold = threshold
        self.tileSize = tileSize
        self.tileOverlap = tileOverlap
        self.device = device
        self.tier = tier
        self.jpegQualityProbe = jpegQualityProbe
        self.weights = weights
        self.peakOK = peakOK
        self.fusion = fusion
        self.applyCalibration = applyCalibration
        self.calibration = calibration
        self.operatingPoint = operatingPoint
        self.cameraOperatingPoint = cameraOperatingPoint
    }

    /// Weight of a detector that has no entry in `weights`.
    public static let fallbackWeight = 0.5

    public static let `default` = VeilConfig(
        threshold: 0.48,
        tileSize: 1024,
        tileOverlap: 64,
        device: "auto",
        tier: "all",
        jpegQualityProbe: 95,
        weights: [
            "chi_square": 1.0,
            "rs_analysis": 1.05,
            "sample_pairs": 0.95,
            "bitplane": 0.85,
            "histogram": 0.7,
            "patchwork": 0.0,
            "dct": 1.0,
            "dft": 0.75,
            "dwt": 0.95,
            "hybrid_dds": 0.8,
            "tree_ring_spectral": 0.9,
            "fourier_mellin": 0.45,
            "block_multiscale": 0.7,
            "srm": 0.9,
            "color_spaces": 0.55,
            "reconstruction": 0.6,
            "higher_order": 0.5,
            "jpeg_ela": 0.55,
            "residual_cnn": 1.15,
            "fsnet_lite": 1.2,
            "wmd": 1.1,
            "foundation": 0.55,
        ],
        peakOK: [
            "chi_square",
            "rs_analysis",
            "bitplane",
            "dct",
            "dwt",
            "hybrid_dds",
            "tree_ring_spectral",
            "residual_cnn",
            "fsnet_lite",
        ],
        fusion: FusionConfig(
            mode: "legacy", jpegFreqWeight: 0.5, fullMean: 0.20, okMean: 0.20, topMean: 0.20, peak: 0.40, topK: 3,
            uncertainty: "peak_ok", tLSB: 0.50, tFreq: 0.50, tClass: 0.48),
        applyCalibration: true,
        calibration: .identity,
        operatingPoint: .generator,
        cameraOperatingPoint: .camera
    )

    /// Port of `veilscan.config.merge_operating_point`.
    public static func mergeOperatingPoint(_ fusion: FusionConfig, _ op: OperatingPoint?) -> FusionConfig {
        var mix = fusion
        guard let op, op.isActive else { return mix }
        if let v = op.tLSB { mix.tLSB = v }
        if let v = op.tFreq { mix.tFreq = v }
        if let v = op.tClass { mix.tClass = v }
        if let id = op.id, !id.isEmpty { mix.operatingPointID = id }
        if let mode = op.fusionMode, !mode.isEmpty { mix.mode = mode }
        return mix
    }
}
