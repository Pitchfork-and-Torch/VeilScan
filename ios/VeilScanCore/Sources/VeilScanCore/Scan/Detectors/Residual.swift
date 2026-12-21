import Foundation

/// Port of `veilscan.detectors.residual`: residual, color-space, reconstruction and
/// higher-order detectors.
public enum ResidualDetectors {
    public static let all: [any Detector] = [
        SRMDetector(), ColorSpaceDetector(), ReconstructionDetector(), HigherOrderDetector(),
        JpegELADetector(),
    ]
}

private func absolute(_ values: [Double]) -> [Double] {
    var out = values
    for i in 0..<out.count { out[i] = abs(out[i]) }
    return out
}

/// KV residual kurtosis, residual co-occurrence entropy and high-pass energy.
public struct SRMDetector: Detector {
    public let name = "srm"
    public let tier = "residual"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DSP.toGray(DetectorSupport.rgb(image))
        let w = gray.width
        let h = gray.height
        let kv = DSP.kvResidual(gray)
        let hp = DSP.highpassResidual(gray, ksize: 5)

        // Horizontal co-occurrence of the residual quantized to -4...4.
        var q = [Int](repeating: 0, count: kv.data.count)
        for i in 0..<q.count {
            q[i] = Int(NP.clip((kv.data[i] / 4.0).rounded(.toNearestOrEven), -4.0, 4.0)) + 4
        }
        var cooc = [Double](repeating: 0, count: 81)
        if w > 1 {
            for y in 0..<h {
                for x in 0..<(w - 1) {
                    cooc[q[y * w + x] * 9 + q[y * w + x + 1]] += 1.0
                }
            }
        }
        let total = NP.sum(cooc) + 1e-12
        var p = cooc
        for i in 0..<p.count { p[i] = cooc[i] / total }
        let coocEntropy = NP.entropyOfDensity(p)

        let k = DSP.kurtosis(kv.data)
        let e = NP.meanSquare(hp.data)
        let score =
            0.4 * DSP.scoreFromStat(k, center: 12.0, scale: 10.0, invert: true)
            + 0.3 * DSP.scoreFromStat(coocEntropy, center: 5.4, scale: 0.8, invert: true)
            + 0.3 * DSP.scoreFromStat(log1p(e), center: 4.5, scale: 1.6)
        var extras = JSONObject()
        extras["kv_kurtosis"] = .double(k)
        extras["cooc_entropy"] = .double(coocEntropy)
        extras["hp_energy"] = .double(e)
        let heatmap = DetectorSupport.normalizedHeatmap(absolute(kv.data), width: w, height: h)
        let explanation =
            "SRM-lite (KV residual + co-occurrence). kurtosis=\(PyFormat.fixed(k, 2)), "
            + "cooc entropy=\(PyFormat.fixed(coocEntropy, 2))."
        return DetectionResult(
            detector: name, score: score, confidence: 0.75, explanation: explanation, heatmap: heatmap,
            extras: extras, tier: tier
        ).clamped()
    }
}

/// Chroma against luma high-pass energy, and saturation entropy.
public struct ColorSpaceDetector: Detector {
    public let name = "color_spaces"
    public let tier = "residual"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        if image.channels < 3 { return skip("need RGB") }
        let rgb = DetectorSupport.rgb(image)
        let ycc = DSP.rgbToYCbCr(rgb)
        let hsv = DSP.rgbToHSV(rgb)
        let yHP = DSP.highpassResidual(ycc.y, ksize: 5)
        let cbHP = DSP.highpassResidual(ycc.cb, ksize: 5)
        let crHP = DSP.highpassResidual(ycc.cr, ksize: 5)
        let chroma = NP.meanSquare(cbHP.data) + NP.meanSquare(crHP.data)
        let luma = NP.meanSquare(yHP.data) + 1e-12
        let ratio = chroma / luma
        let satEntropy = DSP.entropy(hsv.s.data, bins: 64)
        let score =
            0.6 * DSP.scoreFromStat(ratio, center: 0.35, scale: 0.25)
            + 0.4 * DSP.scoreFromStat(satEntropy, center: 5.2, scale: 1.0)
        var extras = JSONObject()
        extras["chroma_luma_hp"] = .double(ratio)
        extras["sat_entropy"] = .double(satEntropy)
        var magnitude = [Double](repeating: 0, count: cbHP.data.count)
        for i in 0..<magnitude.count { magnitude[i] = abs(cbHP.data[i]) + abs(crHP.data[i]) }
        let heatmap = DetectorSupport.normalizedHeatmap(magnitude, width: rgb.width, height: rgb.height)
        let explanation = "Color-space residuals. chroma/luma HP energy=\(PyFormat.fixed(ratio, 3))."
        return DetectionResult(
            detector: name, score: score, confidence: 0.55, explanation: explanation, heatmap: heatmap,
            extras: extras, tier: tier
        ).clamped()
    }
}

/// Energy and kurtosis of what a denoising blur removes.
public struct ReconstructionDetector: Detector {
    public let name = "reconstruction"
    public let tier = "residual"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DSP.toGray(DetectorSupport.rgb(image))
        let hp = DSP.highpassResidual(gray, ksize: 7)
        // The residual of a second, wider blur stays small for natural 1/f content and
        // grows when a high-frequency pattern was added.
        let hp2 = DSP.highpassResidual(gray, ksize: 15)
        let e1 = NP.meanSquare(hp.data) + 1e-12
        let e2 = NP.meanSquare(hp2.data) + 1e-12
        let ratio = e2 / e1
        let k = DSP.kurtosis(hp.data)
        let score =
            0.5 * DSP.scoreFromStat(log1p(e1), center: 4.0, scale: 1.5)
            + 0.5 * DSP.scoreFromStat(k, center: 10.0, scale: 8.0, invert: true)
        var extras = JSONObject()
        extras["hp_energy"] = .double(e1)
        extras["wide_narrow_ratio"] = .double(ratio)
        extras["hp_kurtosis"] = .double(k)
        let heatmap = DetectorSupport.normalizedHeatmap(absolute(hp.data), width: gray.width, height: gray.height)
        let explanation =
            "Denoising reconstruction residual. HP energy=\(PyFormat.fixed(e1, 3)), "
            + "kurtosis=\(PyFormat.fixed(k, 2))."
        return DetectionResult(
            detector: name, score: score, confidence: 0.6, explanation: explanation, heatmap: heatmap,
            extras: extras, tier: tier
        ).clamped()
    }
}

/// Skewness, kurtosis and a row bispectrum proxy of the high-pass residual.
public struct HigherOrderDetector: Detector {
    public let name = "higher_order"
    public let tier = "residual"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DSP.toGray(DetectorSupport.rgb(image))
        let w = gray.width
        let h = gray.height
        let hp = DSP.highpassResidual(gray, ksize: 5)
        let sk = DSP.skewness(hp.data)
        let ku = DSP.kurtosis(hp.data)

        // Column means, accumulated row by row.
        var row = [Double](repeating: 0, count: w)
        hp.data.withUnsafeBufferPointer { p in
            for y in 0..<h {
                for x in 0..<w { row[x] += p[y * w + x] }
            }
        }
        for x in 0..<w { row[x] /= Double(h) }
        let rowMean = NP.mean(row)
        for x in 0..<w { row[x] -= rowMean }
        if w < 32 { return skip("too small") }

        // Cheap 1D bispectral proxy: correlation of the profile with its shifted square.
        var b = 0.0
        if NP.std(row) > 1e-9 {
            let head = Array(row[0..<(w - 1)])
            var squared = [Double](repeating: 0, count: w - 1)
            for x in 1..<w { squared[x - 1] = row[x] * row[x] }
            b = NP.corrcoef(head, squared)
        }
        if !b.isFinite { b = 0.0 }
        let score =
            0.4 * DSP.scoreFromStat(abs(sk), center: 0.35, scale: 0.35)
            + 0.3 * DSP.scoreFromStat(abs(ku - 3.0), center: 6.0, scale: 6.0)
            + 0.3 * DSP.scoreFromStat(abs(b), center: 0.08, scale: 0.08)
        var extras = JSONObject()
        extras["skew"] = .double(sk)
        extras["kurtosis"] = .double(ku)
        extras["row_bispec_proxy"] = .double(b)
        let explanation =
            "Higher-order residual stats. skew=\(PyFormat.fixed(sk, 3)), kurtosis=\(PyFormat.fixed(ku, 2)), "
            + "bispec-proxy=\(PyFormat.fixed(b, 3))."
        return DetectionResult(
            detector: name, score: score, confidence: 0.5, explanation: explanation, extras: extras, tier: tier
        ).clamped()
    }
}

/// Error left by one JPEG recompression (ELA style).
public struct JpegELADetector: Detector {
    public typealias Roundtrip = @Sendable (_ rgb: Raster, _ quality: Int) throws -> Raster

    public let name = "jpeg_ela"
    public let tier = "residual"
    /// JPEG quality of the probe recompression (`jpeg_quality_probe` in the scan config).
    public let quality: Int
    private let roundtrip: Roundtrip?

    /// `roundtrip` replaces the built-in JPEG encode and decode, for testing.
    public init(quality: Int = 95, roundtrip: Roundtrip? = nil) {
        self.quality = quality
        self.roundtrip = roundtrip
    }

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let rgb = DetectorSupport.rgb(image)
        let recon: Raster
        do {
            recon = try (roundtrip ?? jpegRoundtrip)(rgb, quality)
        } catch {
            return skip("JPEG ELA unavailable: \(error)")
        }
        guard recon.width == rgb.width, recon.height == rgb.height, recon.channels == 3 else {
            return skip("JPEG ELA unavailable: recompressed image has a different shape")
        }
        let n = rgb.width * rgb.height
        var squared = [Double](repeating: 0, count: n * 3)
        var counts = [Int](repeating: 0, count: 256)
        var meanAbs = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let d0 = abs(Int(rgb.pixels[i * 3]) - Int(recon.pixels[i * 3]))
            let d1 = abs(Int(rgb.pixels[i * 3 + 1]) - Int(recon.pixels[i * 3 + 1]))
            let d2 = abs(Int(rgb.pixels[i * 3 + 2]) - Int(recon.pixels[i * 3 + 2]))
            squared[i * 3] = Double(d0 * d0)
            squared[i * 3 + 1] = Double(d1 * d1)
            squared[i * 3 + 2] = Double(d2 * d2)
            counts[d0] += 1
            counts[d1] += 1
            counts[d2] += 1
            meanAbs[i] = Double(d0 + d1 + d2) / 3.0
        }
        let mse = NP.mean(squared)
        let scale = NP.percentile(counts: counts, 99) + 1e-9
        for i in 0..<n { meanAbs[i] = NP.clip(meanAbs[i] / scale, 0.0, 1.0) }
        let heatmap = Plane(width: rgb.width, height: rgb.height, data: meanAbs)
        let score = DSP.scoreFromStat(log1p(mse), center: 2.4, scale: 1.2)
        var extras = JSONObject()
        extras["jpeg_q"] = .int(quality)
        extras["ela_mse"] = .double(mse)
        let explanation =
            "JPEG residual (ELA-style) at Q=\(quality), MSE=\(PyFormat.fixed(mse, 3)). "
            + "High-frequency marks often inflate recompression error."
        return DetectionResult(
            detector: name, score: score, confidence: 0.5, explanation: explanation, heatmap: heatmap,
            extras: extras, tier: tier
        ).clamped()
    }
}

/// Encode at `quality` and decode again.
private func jpegRoundtrip(_ rgb: Raster, _ quality: Int) throws -> Raster {
    JPEGCodec.roundtrip(rgb, quality: quality)
}
