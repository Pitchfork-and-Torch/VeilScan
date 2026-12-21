import Foundation

/// The camera-mode verdict attached next to the generator one.
public struct CameraVerdict: Equatable, Sendable {
    public var operatingPointID: String?
    public var status: String
    public var threshold: Double
    public var present: Bool
    public var fprEst: Double?
    public var n: Int?

    public init(operatingPointID: String?, status: String, threshold: Double, present: Bool, fprEst: Double?, n: Int?) {
        self.operatingPointID = operatingPointID
        self.status = status
        self.threshold = threshold
        self.present = present
        self.fprEst = fprEst
        self.n = n
    }

    public func toJSON() -> JSONValue {
        var d = JSONObject()
        d["operating_point_id"] = JSONValue(operatingPointID)
        d["status"] = .string(status)
        d["threshold"] = .double(threshold)
        d["present"] = .bool(present)
        d["fpr_est"] = JSONValue(fprEst)
        d["n"] = JSONValue(n)
        return .object(d)
    }
}

/// Port of `veilscan.types.EnsembleResult`.
public struct EnsembleResult: Sendable {
    public var present: Bool
    public var score: Double
    public var confidence: Double
    public var uncertainty: Double
    public var threshold: Double
    public var explanation: String
    public var detectors: [DetectionResult]
    /// Mean of the active detectors' heatmaps, scaled to a maximum of 1.
    public var heatmap: Plane?
    /// Height, width, channels.
    public var imageShape: [Int]
    public var active: Int
    public var skipped: Int
    public var familyHint: String
    public var lsbScore: Double
    public var freqScore: Double
    public var classScore: Double
    public var operatingPointID: String?
    public var camera: CameraVerdict?
    public var jpegLike: Bool
    public var jpegBlockiness: Double
    public var jpegContainer: Bool
    public var jpegQualityEst: Int?
    public var jpegSubsampling: String?
    public var jpegFreqWeight: Double
    public var jpegLumaQ34: Int?
    public var jpegLumaQ43: Int?
    public var jpegDCTPair3443: Double?
    public var policy: String

    public init(
        present: Bool, score: Double, confidence: Double, uncertainty: Double, threshold: Double, explanation: String,
        detectors: [DetectionResult], heatmap: Plane? = nil, imageShape: [Int] = [], active: Int = 0, skipped: Int = 0,
        familyHint: String = "none", lsbScore: Double = 0.0, freqScore: Double = 0.0, classScore: Double = 0.0,
        operatingPointID: String? = nil, camera: CameraVerdict? = nil, jpegLike: Bool = false,
        jpegBlockiness: Double = 0.0, jpegContainer: Bool = false, jpegQualityEst: Int? = nil,
        jpegSubsampling: String? = nil, jpegFreqWeight: Double = 0.0, jpegLumaQ34: Int? = nil, jpegLumaQ43: Int? = nil,
        jpegDCTPair3443: Double? = nil, policy: String = "generator"
    ) {
        self.present = present
        self.score = score
        self.confidence = confidence
        self.uncertainty = uncertainty
        self.threshold = threshold
        self.explanation = explanation
        self.detectors = detectors
        self.heatmap = heatmap
        self.imageShape = imageShape
        self.active = active
        self.skipped = skipped
        self.familyHint = familyHint
        self.lsbScore = lsbScore
        self.freqScore = freqScore
        self.classScore = classScore
        self.operatingPointID = operatingPointID
        self.camera = camera
        self.jpegLike = jpegLike
        self.jpegBlockiness = jpegBlockiness
        self.jpegContainer = jpegContainer
        self.jpegQualityEst = jpegQualityEst
        self.jpegSubsampling = jpegSubsampling
        self.jpegFreqWeight = jpegFreqWeight
        self.jpegLumaQ34 = jpegLumaQ34
        self.jpegLumaQ43 = jpegLumaQ43
        self.jpegDCTPair3443 = jpegDCTPair3443
        self.policy = policy
    }

    /// Same keys, order, and rounding as the reference `to_json`.
    public func toJSON() -> JSONValue {
        var d = JSONObject()
        d["schema_version"] = .int(ScanSchema.version)
        d["present"] = .bool(present)
        d["score"] = .double(PyFormat.round(score, 6))
        d["confidence"] = .double(PyFormat.round(confidence, 6))
        d["uncertainty"] = .double(PyFormat.round(uncertainty, 6))
        d["threshold"] = .double(threshold)
        d["family_hint"] = .string(familyHint)
        d["lsb_score"] = .double(PyFormat.round(lsbScore, 6))
        d["freq_score"] = .double(PyFormat.round(freqScore, 6))
        d["class_score"] = .double(PyFormat.round(classScore, 6))
        d["operating_point_id"] = JSONValue(operatingPointID)
        d["jpeg_like"] = .bool(jpegLike)
        d["jpeg_blockiness"] = .double(PyFormat.round(jpegBlockiness, 6))
        d["jpeg_container"] = .bool(jpegContainer)
        d["jpeg_quality_est"] = JSONValue(jpegQualityEst)
        d["jpeg_subsampling"] = JSONValue(jpegSubsampling)
        d["jpeg_freq_weight"] = .double(PyFormat.round(jpegFreqWeight, 4))
        d["jpeg_luma_q_34"] = JSONValue(jpegLumaQ34)
        d["jpeg_luma_q_43"] = JSONValue(jpegLumaQ43)
        d["jpeg_dct_pair_34_43"] = JSONValue(jpegDCTPair3443.map { PyFormat.round($0, 6) })
        d["policy"] = .string(policy)
        d["explanation"] = .string(explanation)
        d["active"] = .int(active)
        d["skipped"] = .int(skipped)
        d["image_shape"] = .array(imageShape.map(JSONValue.int))
        d["has_heatmap"] = .bool(heatmap != nil)
        d["detectors"] = .array(detectors.map { $0.toJSON() })
        if let camera { d["camera"] = camera.toJSON() }
        return .object(d)
    }
}

/// Weighted fusion with disagreement as uncertainty. Port of `veilscan.ensemble`.
public enum Ensemble {
    public static let lsbHead = "residual_cnn"
    public static let freqHead = "fsnet_lite"

    /// - Parameters:
    ///   - peakOK: heads allowed to drive the peak term.
    ///   - heatmapSize: height and width of the merged heatmap. Nil takes them from `imageShape`.
    public static func fuse(
        _ results: [DetectionResult], weights: [String: Double], threshold: Double, imageShape: [Int],
        peakOK: [String], mix: FusionConfig = FusionConfig(), heatmapSize: (height: Int, width: Int)? = nil
    ) -> EnsembleResult {
        let active = results.filter { !$0.skipped && $0.confidence > 0.05 }
        let skipped = results.count - active.count
        if active.isEmpty {
            return EnsembleResult(
                present: false, score: 0.0, confidence: 0.0, uncertainty: 1.0, threshold: threshold,
                explanation: "No detector produced a usable score.", detectors: results, imageShape: imageShape,
                active: 0, skipped: skipped, familyHint: "none")
        }

        var w = active.map { max(weights[$0.detector] ?? VeilConfig.fallbackWeight, 0.0) * $0.confidence }
        let s = active.map { $0.score }
        if NP.sum(w) <= 1e-12 {
            w = [Double](repeating: 1.0, count: s.count)
        }
        let wSum = NP.sum(w)
        let fullMean = NP.sum(product(w, s)) / wSum
        let allow = Set(peakOK)
        let okIndex = active.indices.filter { allow.contains(active[$0].detector) }
        let peak: Double
        let topMean: Double
        let okMean: Double
        let uncertaintySource: [Double]
        if !okIndex.isEmpty {
            let sOK = okIndex.map { s[$0] }
            let wOK = okIndex.map { w[$0] }
            peak = NP.max(sOK)
            // argsort of the negated products: largest first, NaN last. NumPy's order among
            // exact ties depends on the machine; ties keep their original order here.
            let key = product(sOK, wOK)
            let order = sOK.indices.sorted { a, b in
                if key[a].isNaN || key[b].isNaN { return !key[a].isNaN && key[b].isNaN }
                return key[a] > key[b]
            }
            let top = Array(order[..<max(0, min(mix.topK, sOK.count))])
            let wTop = top.map { wOK[$0] }
            let sTop = top.map { sOK[$0] }
            topMean = NP.sum(product(wTop, sTop)) / pyMax(NP.sum(wTop), 1e-12)
            okMean = NP.sum(product(wOK, sOK)) / pyMax(NP.sum(wOK), 1e-12)
            uncertaintySource = mix.uncertainty == "peak_ok" ? sOK : s
        } else {
            peak = NP.max(s)
            topMean = fullMean
            okMean = fullMean
            uncertaintySource = s
        }
        let mixScore = mix.fullMean * fullMean + mix.okMean * okMean + mix.topMean * topMean + mix.peak * peak
        let lsbScore = namedScore(active, lsbHead)
        let freqScore = namedScore(active, freqHead)
        var classScore = 0.0
        var firstClassHead = true
        for r in active where allow.contains(r.detector) && r.detector != lsbHead && r.detector != freqHead {
            // Python's max(): keeps the first value unless a later one compares greater.
            if firstClassHead || r.score > classScore { classScore = r.score }
            firstClassHead = false
        }
        let tLSB = mix.tLSB
        let tFreq = mix.tFreq
        let tClass = mix.tClass
        let mode = mix.mode.isEmpty ? "legacy" : mix.mode
        let opID = (mix.operatingPointID ?? "").isEmpty ? nil : mix.operatingPointID

        var score: Double
        let present: Bool
        if mode == "specialist_or" {
            score = pyMax(pyMax(pyMax(lsbScore, freqScore), classScore), mixScore)
            present = lsbScore >= tLSB || freqScore >= tFreq || classScore >= tClass
        } else {
            score = mixScore
            // JPEG arrays pull toward the frequency specialist so its marks are not
            // drowned by hot classical heads.
            if mix.jpegLike && freqScore > 0 {
                let wFreq = min(pyMax(mix.jpegFreqWeight, 0.0), 1.0)
                score = (1.0 - wFreq) * mixScore + wFreq * freqScore
            }
            present = score >= threshold
        }

        let family = familyHint(present, lsbScore, freqScore, classScore, tLSB, tFreq, tClass)
        let uncertainty = uncertaintySource.count > 1 ? NP.std(uncertaintySource) : 0.0
        let coverage = min(1.0, Double(active.count) / 8.0)
        let confidence = NP.clip((1.0 - uncertainty) * (0.5 + 0.5 * coverage), 0.0, 1.0)

        let size = heatmapSize ?? (imageShape.count >= 2 ? (imageShape[0], imageShape[1]) : nil)
        let heatmap = size.flatMap { mergeHeatmaps(active, height: $0.0, width: $0.1) }

        let primary = active.filter { allow.contains($0.detector) }
        let rankSource = primary.isEmpty ? active : primary
        let rankKey = rankSource.map { $0.score * (weights[$0.detector] ?? VeilConfig.fallbackWeight) }
        // sorted(..., reverse=True) is stable: ties keep their original order.
        let ranked = rankSource.indices.sorted { a, b in rankKey[a] > rankKey[b] }.prefix(4)
        let bits = ranked.map { "\(rankSource[$0].detector)=\(PyFormat.fixed(rankSource[$0].score, 2))" }
            .joined(separator: ", ")
        let verdict =
            present
            ? "Ensemble score \(PyFormat.fixed(score, 3)) >= \(PyFormat.fixed(threshold, 2)) (watermark likely). "
            : "Ensemble score \(PyFormat.fixed(score, 3)) < \(PyFormat.fixed(threshold, 2)) (no strong invisible-watermark evidence). "
        let explanation =
            verdict + "family=\(family). Uncertainty \(PyFormat.fixed(uncertainty, 3)). Top: \(bits)."
        return EnsembleResult(
            present: present, score: score, confidence: confidence, uncertainty: uncertainty, threshold: threshold,
            explanation: explanation, detectors: results, heatmap: heatmap, imageShape: imageShape,
            active: active.count, skipped: skipped, familyHint: family, lsbScore: lsbScore, freqScore: freqScore,
            classScore: classScore, operatingPointID: opID, jpegLike: mix.jpegLike)
    }

    /// Python's two-argument `max`: the first argument unless the second compares greater.
    @inline(__always)
    private static func pyMax(_ a: Double, _ b: Double) -> Double {
        b > a ? b : a
    }

    private static func product(_ a: [Double], _ b: [Double]) -> [Double] {
        var out = a
        for i in 0..<out.count { out[i] *= b[i] }
        return out
    }

    private static func namedScore(_ active: [DetectionResult], _ name: String) -> Double {
        for r in active where r.detector == name { return r.score }
        return 0.0
    }

    static func familyHint(
        _ present: Bool, _ lsb: Double, _ freq: Double, _ klass: Double, _ tLSB: Double, _ tFreq: Double,
        _ tClass: Double
    ) -> String {
        if !present { return "none" }
        let lsbHit = lsb >= tLSB
        let freqHit = freq >= tFreq
        let classHit = klass >= tClass
        if lsbHit && freqHit { return "mixed" }
        if lsbHit && !freqHit && (!classHit || lsb >= klass) { return "lsb" }
        if freqHit && !lsbHit && (!classHit || freq >= klass) { return "frequency" }
        if classHit && !lsbHit && !freqHit { return "classical" }
        if lsbHit { return "lsb" }
        if freqHit { return "frequency" }
        return "unknown"
    }

    static func mergeHeatmaps(_ active: [DetectionResult], height h: Int, width w: Int) -> Plane? {
        let maps = active.compactMap { $0.heatmap }
        if maps.isEmpty { return nil }
        var acc = [Double](repeating: 0, count: h * w)
        for m in maps {
            let mm = m.height == h && m.width == w ? m : resizeLinear(m, width: w, height: h)
            for i in 0..<acc.count { acc[i] += mm.data[i] }
        }
        let n = Double(maps.count)
        var mx = -Double.infinity
        for i in 0..<acc.count {
            acc[i] /= n
            if acc[i] > mx { mx = acc[i] }
        }
        if mx > 0 {
            for i in 0..<acc.count { acc[i] /= mx }
        }
        return Plane(width: w, height: h, data: acc)
    }

    /// Bilinear resize with pixel centers aligned as `cv2.resize(..., INTER_LINEAR)` aligns
    /// them. Only heatmaps pass through here, so this stays in Double rather than
    /// following OpenCV's Float arithmetic.
    static func resizeLinear(_ m: Plane, width w: Int, height h: Int) -> Plane {
        if m.width == 0 || m.height == 0 || w == 0 || h == 0 { return Plane(width: w, height: h) }
        func taps(_ dst: Int, _ src: Int) -> (lo: [Int], hi: [Int], frac: [Double]) {
            var lo = [Int](repeating: 0, count: dst)
            var hi = [Int](repeating: 0, count: dst)
            var frac = [Double](repeating: 0, count: dst)
            let scale = Double(src) / Double(dst)
            for i in 0..<dst {
                var f = (Double(i) + 0.5) * scale - 0.5
                var i0 = Int(f.rounded(.down))
                f -= Double(i0)
                if i0 < 0 {
                    i0 = 0
                    f = 0
                }
                if i0 >= src - 1 {
                    i0 = src - 1
                    f = 0
                }
                lo[i] = i0
                hi[i] = min(i0 + 1, src - 1)
                frac[i] = f
            }
            return (lo, hi, frac)
        }
        let tx = taps(w, m.width)
        let ty = taps(h, m.height)
        var out = [Double](repeating: 0, count: w * h)
        m.data.withUnsafeBufferPointer { src in
            for y in 0..<h {
                let r0 = ty.lo[y] * m.width
                let r1 = ty.hi[y] * m.width
                let fy = ty.frac[y]
                for x in 0..<w {
                    let fx = tx.frac[x]
                    let top = src[r0 + tx.lo[x]] * (1 - fx) + src[r0 + tx.hi[x]] * fx
                    let bottom = src[r1 + tx.lo[x]] * (1 - fx) + src[r1 + tx.hi[x]] * fx
                    out[y * w + x] = top * (1 - fy) + bottom * fy
                }
            }
        }
        return Plane(width: w, height: h, data: out)
    }
}
