import Foundation

/// What to run and how to decide. The defaults reproduce `veilscan scan PATH`.
public struct ScanOptions: Sendable {
    /// "all", or a tier name to stop at: "fast", "frequency", ...
    public var tier: String
    /// Decision threshold. A locked operating point in the configuration overrides it.
    public var threshold: Double?
    /// "generator", "camera", or "both". Anything else is read as "generator".
    public var policy: String
    /// Restrict the run to these detector names.
    public var detectors: [String]?
    /// Networks for the deep detectors. Without them those detectors skip.
    public var models: DeepModels
    /// Cancellation and progress. Progress names each detector as it starts.
    public var control: RunControl
    public var config: VeilConfig
    /// Directory the networks were read from; the deep detectors report it.
    public var checkpointDirectory: String
    /// Clean images for the black-box detector.
    public var referenceImages: [Raster]?
    /// Longest side of the stitched heatmaps of an image large enough to be tiled.
    /// 0 stitches at full resolution, which takes two planes of the image size per detector.
    public var heatmapLimit: Int

    public init(
        tier: String = VeilConfig.default.tier, threshold: Double? = nil, policy: String = "generator",
        detectors: [String]? = nil, models: DeepModels = .none, control: RunControl = .none,
        config: VeilConfig = .default, checkpointDirectory: String = "", referenceImages: [Raster]? = nil,
        heatmapLimit: Int = 1024
    ) {
        self.tier = tier
        self.threshold = threshold
        self.policy = policy
        self.detectors = detectors
        self.models = models
        self.control = control
        self.config = config
        self.checkpointDirectory = checkpointDirectory
        self.referenceImages = referenceImages
        self.heatmapLimit = heatmapLimit
    }
}

public struct ScanError: Error, CustomStringConvertible, Sendable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String { message }

    public static let cancelled = ScanError("cancelled")
}

/// Run detectors, tiled for large images, then fuse. Port of `veilscan.engine` and of
/// the scan entry points of `veilscan.api`.
public enum ScanEngine {
    /// Port of `api.analyze_path` for bytes already read. Refuses hunt-only containers,
    /// decodes, scans, and applies the presence policy.
    public static func analyze(data: [UInt8], options: ScanOptions = ScanOptions()) throws -> EnsembleResult {
        let kind = Container.sniffKind(data)
        if let label = Container.huntOnlyKinds[kind] {
            throw ScanError("\(label) is a hunt target, not an image scan. Use: veilscan hunt")
        }
        let rgb = try ImageLoading.loadRGB(data)
        return try run(rgb: rgb, sourceBytes: data, options: options)
    }

    /// Scan decoded pixels. `sourceBytes` is the file they came from, when there is one;
    /// its JPEG markers steer the fusion. A run that cannot proceed (cancelled, or an
    /// unknown tier) comes back as an empty verdict whose explanation says why.
    public static func analyze(
        rgb: Raster, sourceBytes: [UInt8]?, options: ScanOptions = ScanOptions()
    ) -> EnsembleResult {
        do {
            return try run(rgb: rgb, sourceBytes: sourceBytes, options: options)
        } catch {
            var result = EnsembleResult(
                present: false, score: 0.0, confidence: 0.0, uncertainty: 1.0,
                threshold: options.threshold ?? options.config.threshold, explanation: "\(error)", detectors: [],
                imageShape: [rgb.height, rgb.width, 3])
            result.policy = normalizedPolicy(options.policy)
            return result
        }
    }

    /// The throwing form of `analyze(rgb:sourceBytes:options:)`.
    public static func run(rgb image: Raster, sourceBytes: [UInt8]?, options: ScanOptions) throws -> EnsembleResult {
        var rgb = image
        if image.channels != 3 {
            let mode = image.channels == 4 ? "RGBA" : (image.channels == 2 ? "LA" : "L")
            rgb = DecodedImage(
                format: "", mode: mode, width: image.width, height: image.height, channels: image.channels,
                pixels: image.pixels
            ).rgb()
        }
        let fused = try analyzeImage(rgb, sourceBytes: sourceBytes, options: options)
        return applyPresentPolicy(fused, options.policy)
    }

    // MARK: Detector runs

    static func analyzeImage(_ rgb: Raster, sourceBytes: [UInt8]?, options: ScanOptions) throws -> EnsembleResult {
        let cfg = options.config
        let context = AnalyzeContext(referenceImages: options.referenceImages)
        let registry = DetectorRegistry.all(
            models: options.models, checkpointDirectory: options.checkpointDirectory,
            jpegQualityProbe: cfg.jpegQualityProbe)
        let dets = try DetectorRegistry.select(registry, names: options.detectors, tier: options.tier)
        let h = rgb.height
        let w = rgb.width
        let shape = [h, w, 3]
        let pieces = ImageLoading.tiles(width: w, height: h, tile: cfg.tileSize, overlap: cfg.tileOverlap)
        let control = options.control
        let total = Double(max(1, dets.count * pieces.count))
        var done = 0.0
        defer { SpectrumCache.shared.clear() }

        func runOne(_ detector: any Detector, _ pixels: Raster) throws -> DetectionResult {
            if control.isCancelled() { throw ScanError.cancelled }
            control.progress(detector.name, done / total)
            done += 1
            return detector.analyze(pixels, context: context).clamped()
        }

        if pieces.count == 1 {
            var results: [DetectionResult] = []
            results.reserveCapacity(dets.count)
            for d in dets { results.append(try runOne(d, rgb)) }
            return fuseCalibrated(results, options: options, shape: shape, rgb: rgb, sourceBytes: sourceBytes)
        }

        // Per detector the best tile wins: a mark in one tile is enough. Heatmaps are
        // stitched by averaging where tiles overlap, on a grid coarse enough to hold.
        let cell = options.heatmapLimit > 0 ? max(1, (max(h, w) + options.heatmapLimit - 1) / options.heatmapLimit) : 1
        let gridW = (w + cell - 1) / cell
        let gridH = (h + cell - 1) / cell
        var perDetector = [[DetectionResult]](repeating: [], count: dets.count)
        var sums = [[Double]?](repeating: nil, count: dets.count)
        var counts = [[Double]?](repeating: nil, count: dets.count)
        for piece in pieces {
            let crop = rgb.cropped(x0: piece.x1, y0: piece.y1, x1: piece.x2, y1: piece.y2)
            for (index, d) in dets.enumerated() {
                let r = try runOne(d, crop)
                perDetector[index].append(r)
                guard var hm = r.heatmap else { continue }
                if hm.width != crop.width || hm.height != crop.height {
                    hm = Ensemble.resizeLinear(hm, width: crop.width, height: crop.height)
                }
                if sums[index] == nil {
                    sums[index] = [Double](repeating: 0, count: gridW * gridH)
                    counts[index] = [Double](repeating: 0, count: gridW * gridH)
                }
                hm.data.withUnsafeBufferPointer { src in
                    for y in 0..<crop.height {
                        let row = ((piece.y1 + y) / cell) * gridW
                        for x in 0..<crop.width {
                            let g = row + (piece.x1 + x) / cell
                            sums[index]![g] += src[y * crop.width + x]
                            counts[index]![g] += 1.0
                        }
                    }
                }
            }
        }

        var merged: [DetectionResult] = []
        for index in dets.indices {
            let rs = perDetector[index]
            guard let first = rs.first else { continue }
            let live = rs.filter { !$0.skipped }
            guard var best = live.first else {
                merged.append(first)
                continue
            }
            for r in live.dropFirst() where r.score > best.score { best = r }
            if let acc = sums[index], let cnt = counts[index] {
                var data = acc
                for i in 0..<data.count { data[i] /= max(cnt[i], 1.0) }
                best.heatmap = Plane(width: gridW, height: gridH, data: data)
            }
            best.extras["tile_max"] = .double(best.score)
            best.extras["tile_mean"] = .double(NP.mean(live.map { $0.score }))
            merged.append(best)
        }
        return fuseCalibrated(
            merged, options: options, shape: shape, rgb: rgb, sourceBytes: sourceBytes, heatmapSize: (gridH, gridW))
    }

    // MARK: Fusion

    static func fuseCalibrated(
        _ results: [DetectionResult], options: ScanOptions, shape: [Int], rgb: Raster, sourceBytes: [UInt8]?,
        heatmapSize: (height: Int, width: Int)? = nil
    ) -> EnsembleResult {
        let cfg = options.config
        let op = cfg.operatingPoint
        var mix = VeilConfig.mergeOperatingPoint(cfg.fusion, op)
        var threshold = options.threshold ?? cfg.threshold
        if let op, op.status == "locked", let locked = op.threshold, mix.mode != "specialist_or" {
            threshold = locked
        }
        let info = JPEGMeta.inspect(sourceBytes)
        let container = info.container
        let blockiness = DSP.jpegBlockiness(rgb)
        let like = container || blockiness >= 1.10
        mix.jpegLike = like
        mix.jpegFreqWeight = JPEGMeta.freqWeight(info.qualityEst, jpegLike: like, blockiness: blockiness)

        var fused: EnsembleResult
        if cfg.applyCalibration {
            let cal = cfg.calibration
            var scored = results
            for i in scored.indices where !scored[i].skipped {
                scored[i].score = Calibration.applyAffine(cal.detectors[scored[i].detector], scored[i].score)
                scored[i] = scored[i].clamped()
            }
            fused = Ensemble.fuse(
                scored, weights: cfg.weights, threshold: threshold, imageShape: shape, peakOK: cfg.peakOK, mix: mix,
                heatmapSize: heatmapSize)
            fused.score = NP.clip(Calibration.applyAffine(cal.ensemble, fused.score), 0.0, 1.0)
            if mix.mode != "specialist_or" { fused.present = fused.score >= fused.threshold }
        } else {
            fused = Ensemble.fuse(
                results, weights: cfg.weights, threshold: threshold, imageShape: shape, peakOK: cfg.peakOK, mix: mix,
                heatmapSize: heatmapSize)
        }
        stampJPEG(&fused, mix: mix, blockiness: blockiness, container: container, info: info)
        attachCamera(&fused, cfg)
        return fused
    }

    static func stampJPEG(
        _ fused: inout EnsembleResult, mix: FusionConfig, blockiness: Double, container: Bool, info: JPEGInfo
    ) {
        fused.jpegBlockiness = blockiness
        fused.jpegLike = mix.jpegLike
        fused.jpegContainer = container
        fused.jpegQualityEst = info.qualityEst
        fused.jpegSubsampling = (info.subsampling ?? "").isEmpty ? nil : info.subsampling
        fused.jpegFreqWeight = mix.jpegFreqWeight
        fused.jpegLumaQ34 = info.lumaQ34
        fused.jpegLumaQ43 = info.lumaQ43
        fused.jpegDCTPair3443 = nil
        for d in fused.detectors where d.detector == "dct" && !d.skipped {
            if let raw = d.extras["pair_34_43"]?.doubleValue {
                fused.jpegDCTPair3443 = raw
                break
            }
        }
    }

    static func attachCamera(_ fused: inout EnsembleResult, _ cfg: VeilConfig) {
        guard let cam = cfg.cameraOperatingPoint, cam.isActive, let t = cam.threshold else { return }
        fused.camera = CameraVerdict(
            operatingPointID: cam.id, status: cam.status, threshold: t, present: fused.score >= t, fprEst: cam.fprEst,
            n: cam.n)
    }

    static func normalizedPolicy(_ policy: String) -> String {
        let p = policy.pyStrip().lowercased()
        return ["generator", "camera", "both"].contains(p) ? p : "generator"
    }

    /// Port of `engine.apply_present_policy`: under "camera" the camera operating point
    /// decides `present` and supplies the threshold reported.
    public static func applyPresentPolicy(_ result: EnsembleResult, _ policy: String) -> EnsembleResult {
        var fused = result
        let p = normalizedPolicy(policy)
        fused.policy = p
        if p == "camera", let camera = fused.camera {
            fused.present = camera.present
            fused.threshold = camera.threshold
            if let id = camera.operatingPointID, !id.isEmpty { fused.operatingPointID = id }
        }
        return fused
    }
}
