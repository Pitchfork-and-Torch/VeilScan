import Foundation

// Transform-domain detectors: DCT, DFT, DWT, hybrid, Tree-Ring spectral, Fourier-Mellin.
// Port of `veilscan.detectors.frequency`.

public enum FrequencyDetectors {
    /// In the order the reference registers them.
    public static let all: [any Detector] = [
        DCTDetector(), DFTDetector(), DWTDetector(), HybridDDSDetector(), TreeRingSpectralDetector(),
        FourierMellinDetector(), BlockMultiscaleDetector(),
    ]
}

/// Each value of `map` repeated over an 8 x 8 cell.
private func repeat8(_ map: [Double], rows: Int, cols: Int) -> Plane {
    var out = [Double](repeating: 0, count: rows * cols * 64)
    let width = cols * 8
    out.withUnsafeMutableBufferPointer { o in
        for i in 0..<rows {
            for j in 0..<cols {
                let v = map[i * cols + j]
                for y in 0..<8 {
                    let row = (i * 8 + y) * width + j * 8
                    for x in 0..<8 { o[row + x] = v }
                }
            }
        }
    }
    return Plane(width: width, height: rows * 8, data: out)
}

public struct DCTDetector: Detector {
    public let name = "dct"
    public let tier = "fast"

    public init() {}

    /// Raster positions (u, v) of an 8 x 8 block with 4 <= u + v <= 10.
    static let midBand: [Int] = {
        var out: [Int] = []
        for u in 0..<8 {
            for v in 0..<8 where u + v >= 4 && u + v <= 10 { out.append(u * 8 + v) }
        }
        return out
    }()

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DSP.toGray(image)
        let rows = gray.height / 8
        let cols = gray.width / 8
        if rows == 0 || cols == 0 { return skip("too small for 8x8 DCT") }
        let mask = DCTDetector.midBand
        let nMid = mask.count
        var midEnergy = [Double](repeating: 0, count: rows * cols)
        var midAll = [Double](repeating: 0, count: rows * cols * nMid)
        var pairVals = [Double](repeating: 0, count: rows * cols)
        var block = [Float](repeating: 0, count: 64)
        var squares = [Float](repeating: 0, count: nMid)
        let width = gray.width
        gray.data.withUnsafeBufferPointer { g in
            block.withUnsafeMutableBufferPointer { c in
                squares.withUnsafeMutableBufferPointer { sq in
                    for i in 0..<rows {
                        for j in 0..<cols {
                            for y in 0..<8 {
                                let src = (i * 8 + y) * width + j * 8
                                for x in 0..<8 { c[y * 8 + x] = Float(g[src + x]) }
                            }
                            SpectralDSP.dct8x8(c.baseAddress!)
                            let b = i * cols + j
                            for k in 0..<nMid {
                                let v = c[mask[k]]
                                sq[k] = v * v
                                midAll[b * nMid + k] = Double(v)
                            }
                            // The mean of the squares is taken in single precision.
                            midEnergy[b] = Double(NP.pairwise(UnsafePointer(sq.baseAddress!), nMid) / Float(nMid))
                            pairVals[b] = abs(Double(c[3 * 8 + 4])) + abs(Double(c[4 * 8 + 3]))
                        }
                    }
                }
            }
        }
        let e = NP.mean(midEnergy)
        let k = DSP.kurtosis(midAll)
        let lap = DSP.laplacianNegLogLike(midAll)
        let pair = NP.mean(pairVals)
        // Extra mid-band energy and less-Laplacian AC both read as watermark-like.
        let score =
            0.55 * DSP.scoreFromStat(log1p(e), center: 0.95, scale: 0.35)
            + 0.30 * DSP.scoreFromStat(k, center: 40.0, scale: 18.0, invert: true)
            + 0.15 * DSP.scoreFromStat(lap, center: -0.4, scale: 0.25)
        let top = NP.max(midEnergy) + 1e-9
        let heatmap = repeat8(midEnergy.map { $0 / top }, rows: rows, cols: cols)
        var extras = JSONObject()
        extras["mid_energy"] = .double(e)
        extras["kurtosis"] = .double(k)
        extras["laplacian_nll_gap"] = .double(lap)
        extras["pair_34_43"] = .double(pair)
        let expl =
            "Block DCT mid-band. energy=\(PyFormat.fixed(e, 3)), kurtosis=\(PyFormat.fixed(k, 2)), "
            + "Laplacian gap=\(PyFormat.fixed(lap, 3)), pair(3,4)+(4,3)=\(PyFormat.fixed(pair, 2)). "
            + "Robust classical marks live here."
        return DetectionResult(
            detector: name, score: score, confidence: 0.8, explanation: expl, heatmap: heatmap, extras: extras,
            tier: tier
        ).clamped()
    }
}

public struct DFTDetector: Detector {
    public let name = "dft"
    public let tier = "fast"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DSP.toGray(image)
        let mag = SpectrumCache.shared.logMagnitude(of: image, gray: gray)
        // The reference undoes its own log1p here; the round trip is kept so the
        // profile carries the same rounding.
        var linear = mag
        for i in 0..<linear.count { linear[i] = expm1(linear[i]) }
        let rad = SpectralDSP.radialProfile(linear, width: gray.width, height: gray.height)
        if rad.count < 16 { return skip("spectrum too small") }
        // Fit log-log 1/f in the mid radial band; the residual at high frequency is the cue.
        let n = rad.count - 1
        var x = [Double](repeating: 0, count: n)
        var y = [Double](repeating: 0, count: n)
        for i in 0..<n {
            x[i] = log(Double(i + 1))
            y[i] = log(rad[i + 1] + 1e-12)
        }
        let lo = max(4, rad.count / 16)
        let hi = min(n, max(8, rad.count / 2))
        var a = [Double](repeating: 1.0, count: 2 * (hi - lo))
        for i in lo..<hi { a[2 * (i - lo)] = x[i] }
        let fit = LinearAlgebra.leastSquares(a, rows: hi - lo, cols: 2, Array(y[lo..<hi]))
        let slope = fit[0]
        let intercept = fit[1]
        var resid = [Double](repeating: 0, count: n)
        for i in 0..<n { resid[i] = y[i] - (slope * x[i] + intercept) }
        let excess = NP.mean(Array(resid[Int(0.65 * Double(n))...]))
        let score = DSP.scoreFromStat(excess, center: 0.15, scale: 0.35)
        var extras = JSONObject()
        extras["one_over_f_slope"] = .double(slope)
        extras["high_freq_excess"] = .double(excess)
        let expl =
            "DFT radial 1/f fit. slope=\(PyFormat.fixed(slope, 3)) (photos ~ -1 to -3), "
            + "high-freq residual=\(PyFormat.fixed(excess, 3))."
        let low = NP.min(mag)
        let span = NP.max(mag) - low + 1e-9
        let heatmap = Plane(width: gray.width, height: gray.height, data: mag.map { ($0 - low) / span })
        return DetectionResult(
            detector: name, score: score, confidence: 0.65, explanation: expl, heatmap: heatmap, extras: extras,
            tier: tier
        ).clamped()
    }
}

public struct DWTDetector: Detector {
    public let name = "dwt"
    public let tier = "frequency"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DSP.toGray(image)
        let bands = DSP.haarDWT2(gray)
        // The reference fails on an empty subband and reports it through its crash guard.
        if bands.hh.data.isEmpty {
            return skip("crashed: IndexError: index -1 is out of bounds for axis 0 with size 0")
        }
        let eLL = NP.meanSquare(bands.ll.data) + 1e-12
        let eHH = NP.meanSquare(bands.hh.data)
        let eLH = NP.meanSquare(bands.lh.data)
        let eHL = NP.meanSquare(bands.hl.data)
        let ratio = (eHH + eLH + eHL) / eLL
        let kHH = DSP.kurtosis(bands.hh.data)
        let score =
            0.7 * DSP.scoreFromStat(log1p(ratio * 1000.0), center: 0.8, scale: 0.7)
            + 0.3 * DSP.scoreFromStat(kHH, center: 1.5, scale: 3.0)
        var extras = JSONObject()
        extras["hh_ll"] = .double(eHH / eLL)
        extras["detail_ll"] = .double(ratio)
        extras["hh_kurtosis"] = .double(kHH)
        var absHH = bands.hh.data
        for i in 0..<absHH.count { absHH[i] = abs(absHH[i]) }
        let scale = NP.percentile(absHH, 99) + 1e-9
        for i in 0..<absHH.count { absHH[i] = NP.clip(absHH[i] / scale, 0, 1) }
        let heatmap = Plane(width: bands.hh.width, height: bands.hh.height, data: absHH)
        let expl =
            "Haar DWT. detail/LL energy=\(PyFormat.fixed(ratio, 4)), HH kurtosis=\(PyFormat.fixed(kHH, 2)). "
            + "DWT marks inflate high-frequency subbands."
        return DetectionResult(
            detector: name, score: score, confidence: 0.78, explanation: expl, heatmap: heatmap, extras: extras,
            tier: tier
        ).clamped()
    }
}

public struct HybridDDSDetector: Detector {
    public let name = "hybrid_dds"
    public let tier = "frequency"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DSP.toGray(image)
        let dwt = DSP.haarDWT2(gray)
        var ratios: [Double] = []
        var block = [Float](repeating: 0, count: 64)
        var work = [Double](repeating: 0, count: 64)
        for band in [dwt.lh, dwt.hl] {
            let rows = band.height / 8
            let cols = band.width / 8
            if rows == 0 || cols == 0 { continue }
            ratios.reserveCapacity(ratios.count + rows * cols)
            band.data.withUnsafeBufferPointer { p in
                block.withUnsafeMutableBufferPointer { c in
                    work.withUnsafeMutableBufferPointer { w in
                        for i in 0..<rows {
                            for j in 0..<cols {
                                for y in 0..<8 {
                                    let src = (i * 8 + y) * band.width + j * 8
                                    for x in 0..<8 { c[y * 8 + x] = Float(p[src + x]) }
                                }
                                SpectralDSP.dct8x8(c.baseAddress!)
                                for k in 0..<64 { w[k] = Double(c[k]) }
                                LinearAlgebra.orthogonalizeColumns(w.baseAddress!, m: 8, n: 8)
                                // Largest two column norms are the leading singular values.
                                var first = 0.0
                                var second = 0.0
                                for col in 0..<8 {
                                    var s = 0.0
                                    for r in 0..<8 { s += w[col * 8 + r] * w[col * 8 + r] }
                                    if s > first {
                                        second = first
                                        first = s
                                    } else if s > second {
                                        second = s
                                    }
                                }
                                // The reference holds singular values in single precision.
                                let s0 = Float(first.squareRoot())
                                let s1 = Float(second.squareRoot())
                                if s0 > 1e-9 { ratios.append(Double(s1 / s0)) }
                            }
                        }
                    }
                }
            }
        }
        if ratios.isEmpty { return skip("not enough DWT-DCT blocks") }
        let ratio = NP.mean(ratios)
        let score = DSP.scoreFromStat(ratio, center: 0.48, scale: 0.08)
        var extras = JSONObject()
        extras["mean_sigma2_over_sigma1"] = .double(ratio)
        extras["n_blocks"] = .int(ratios.count)
        let expl =
            "Hybrid DWT-DCT-SVD (DDS-style). mean \u{03C3}2/\u{03C3}1=\(PyFormat.fixed(ratio, 4)). "
            + "SVD tweaks flatten the singular spectrum of mid-band blocks."
        return DetectionResult(
            detector: name, score: score, confidence: 0.7, explanation: expl, extras: extras, tier: tier
        ).clamped()
    }
}

public struct TreeRingSpectralDetector: Detector {
    public let name = "tree_ring_spectral"
    public let tier = "frequency"

    public init() {}

    struct Ring {
        var score: Double
        var bestRadius: Int
        var ringCue: Double
        var minAngularCV: Double
        var peakExcess: Double
        var heatmap: Plane
    }

    /// Ring statistics of one centered magnitude spectrum. Nil when too few radii fit.
    static func ringOne(_ mag: [Double], width w: Int, height h: Int) -> Ring? {
        let cy = h / 2
        let cx = w / 2
        let rmax = Int(Double(min(cy, cx)) * 0.85)
        let rLo = max(8, Int(0.16 * Double(rmax)))
        if rmax - rLo < 8 { return nil }
        let nRadii = rmax - rLo

        // A pixel at distance r belongs to radius rr when rr - 0.6 <= r < rr + 0.6, so to
        // at most two radii. Values are gathered per radius in row-major order, the order
        // a boolean mask yields them.
        @inline(__always)
        func candidates(_ r: Double, _ body: (Int) -> Void) {
            let first = Int((r - 0.6).rounded(.down))
            for rr in first...first + 2 where rr >= rLo && rr < rmax {
                if r >= Double(rr) - 0.6 && r < Double(rr) + 0.6 { body(rr - rLo) }
            }
        }
        let reach = Double(rmax) + 0.6
        let y0 = max(0, cy - rmax - 1)
        let y1 = min(h, cy + rmax + 2)
        let x0 = max(0, cx - rmax - 1)
        let x1 = min(w, cx + rmax + 2)
        var counts = [Int](repeating: 0, count: nRadii)
        for y in y0..<y1 {
            let dy2 = (y - cy) * (y - cy)
            for x in x0..<x1 {
                let r = Double(dy2 + (x - cx) * (x - cx)).squareRoot()
                if r >= reach { continue }
                candidates(r) { counts[$0] += 1 }
            }
        }
        var starts = [Int](repeating: 0, count: nRadii + 1)
        for i in 0..<nRadii { starts[i + 1] = starts[i] + counts[i] }
        var values = [Double](repeating: 0, count: starts[nRadii])
        var fill = Array(starts[..<nRadii])
        mag.withUnsafeBufferPointer { m in
            for y in y0..<y1 {
                let dy2 = (y - cy) * (y - cy)
                for x in x0..<x1 {
                    let r = Double(dy2 + (x - cx) * (x - cx)).squareRoot()
                    if r >= reach { continue }
                    let v = m[y * w + x]
                    candidates(r) {
                        values[fill[$0]] = v
                        fill[$0] += 1
                    }
                }
            }
        }

        var rad: [Double] = []
        var circCV: [Double] = []
        var radii: [Int] = []
        values.withUnsafeBufferPointer { p in
            for i in 0..<nRadii where counts[i] >= 16 {
                let run = UnsafeBufferPointer(rebasing: p[starts[i]..<starts[i + 1]])
                let mean = NP.mean(run)
                var dev = [Double](repeating: 0, count: run.count)
                for k in 0..<run.count {
                    let d = run[k] - mean
                    dev[k] = d * d
                }
                let std = NP.mean(dev).squareRoot()
                radii.append(rLo + i)
                rad.append(mean)
                circCV.append(std / (mean + 1e-9))
            }
        }
        if rad.count < 8 { return nil }
        let n = rad.count
        var logR = [Double](repeating: 0, count: n)
        var logE = [Double](repeating: 0, count: n)
        var a = [Double](repeating: 1.0, count: 2 * n)
        for i in 0..<n {
            logR[i] = log(Double(radii[i]) + 1e-6)
            logE[i] = log(rad[i] + 1e-12)
            a[2 * i] = logR[i]
        }
        let fit = LinearAlgebra.leastSquares(a, rows: n, cols: 2, logE)
        var excess = [Double](repeating: 0, count: n)
        var idx = 0
        var bestCue = 0.0
        for i in 0..<n {
            let pred = exp(fit[0] * logR[i] + fit[1])
            excess[i] = (rad[i] - pred) / (pred + 1e-12)
            let cue = excess[i] / (circCV[i] + 0.08)
            // argmax: the first NaN wins, otherwise the first largest.
            if i == 0 || (!bestCue.isNaN && (cue.isNaN || cue > bestCue)) {
                bestCue = cue
                idx = i
            }
        }
        let minCV = NP.min(circCV)
        let peakExcess = excess[idx]
        let score =
            0.45 * DSP.scoreFromStat(minCV, center: 0.42, scale: 0.14, invert: true)
            + 0.55 * DSP.scoreFromStat(peakExcess, center: 1.15, scale: 0.45)
        let bestR = radii[idx]
        var hm = [Double](repeating: 0, count: w * h)
        let lower = Double(bestR) - 1.5
        let upper = Double(bestR) + 1.5
        for y in max(0, cy - bestR - 2)..<min(h, cy + bestR + 3) {
            let dy2 = (y - cy) * (y - cy)
            for x in max(0, cx - bestR - 2)..<min(w, cx + bestR + 3) {
                let r = Double(dy2 + (x - cx) * (x - cx)).squareRoot()
                if r >= lower && r <= upper { hm[y * w + x] = 1.0 }
            }
        }
        return Ring(
            score: score, bestRadius: bestR, ringCue: bestCue, minAngularCV: minCV, peakExcess: peakExcess,
            heatmap: Plane(width: w, height: h, data: hm))
    }

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DSP.toGray(image)
        var found: [(name: String, ring: Ring)] = []
        let full = SpectrumCache.shared.centeredMagnitude(of: image, gray: gray)
        if let ring = TreeRingSpectralDetector.ringOne(full, width: gray.width, height: gray.height) {
            found.append(("full", ring))
        }
        if min(gray.height, gray.width) >= 48 {
            let half = CVCompat.resizeArea(gray, width: max(24, gray.width / 2), height: max(24, gray.height / 2))
            let mag = SpectralDSP.centeredMagnitude(half)
            if let ring = TreeRingSpectralDetector.ringOne(mag, width: half.width, height: half.height) {
                found.append(("half", ring))
            }
        }
        guard var best = found.first else { return skip("not enough radii at any scale") }
        // max(): the first scale keeps a tie.
        for entry in found.dropFirst() where entry.ring.score > best.ring.score { best = entry }
        var extras = JSONObject()
        extras["score"] = .double(best.ring.score)
        extras["best_radius"] = .int(best.ring.bestRadius)
        extras["ring_cue"] = .double(best.ring.ringCue)
        extras["min_angular_cv"] = .double(best.ring.minAngularCV)
        extras["peak_excess"] = .double(best.ring.peakExcess)
        extras["best_scale"] = .string(best.name)
        var scaleScores = JSONObject()
        for entry in found { scaleScores[entry.name] = .double(entry.ring.score) }
        extras["scale_scores"] = .object(scaleScores)
        let expl =
            "Tree-Ring-style circular FFT (multi-scale). best=\(best.name) "
            + "r=\(best.ring.bestRadius)px cue=\(PyFormat.fixed(best.ring.ringCue, 4)). Pixel proxy; not DDIM inversion."
        return DetectionResult(
            detector: name, score: best.ring.score, confidence: 0.7, explanation: expl, heatmap: best.ring.heatmap,
            extras: extras, tier: tier
        ).clamped()
    }
}

public struct FourierMellinDetector: Detector {
    public let name = "fourier_mellin"
    public let tier = "frequency"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DSP.toGray(image)
        let mag = SpectrumCache.shared.logMagnitude(of: image, gray: gray)
        let h = gray.height
        let w = gray.width
        let cy = Double(h) / 2.0
        let cx = Double(w) / 2.0
        // Log-polar resample of the magnitude: a cheap geometric invariant.
        let nR = 64
        let nA = 128
        let exponents = NP.linspace(0, log10(min(cy, cx) * 0.9 + 1e-6), nR)
        let angleStep = 2 * Double.pi / Double(nA)
        var sines = [Double](repeating: 0, count: nA)
        var cosines = [Double](repeating: 0, count: nA)
        for k in 0..<nA {
            let angle = Double(k) * angleStep
            sines[k] = sin(angle)
            cosines[k] = cos(angle)
        }
        // An index clipped into an empty range lands on -1 in the reference and wraps to
        // the last row or column; only a one-pixel side gets there.
        @inline(__always)
        func wrap(_ i: Int, _ n: Int) -> Int { i < 0 ? i + n : i }
        var prof = [Double](repeating: 0, count: nR)
        var row = [Double](repeating: 0, count: nA)
        mag.withUnsafeBufferPointer { m in
            for i in 0..<nR {
                let r = pow(10.0, exponents[i])
                for k in 0..<nA {
                    let yy = cy + r * sines[k]
                    let xx = cx + r * cosines[k]
                    let xi = Int(NP.clip(xx.rounded(.down), -1e15, 1e15))
                    let yi = Int(NP.clip(yy.rounded(.down), -1e15, 1e15))
                    let x0 = xi < 0 ? min(0, w - 2) : (xi > w - 2 ? w - 2 : xi)
                    let y0 = yi < 0 ? min(0, h - 2) : (yi > h - 2 ? h - 2 : yi)
                    let dx = xx - Double(x0)
                    let dy = yy - Double(y0)
                    let ya = wrap(y0, h) * w
                    let yb = wrap(y0 + 1, h) * w
                    let xa = wrap(x0, w)
                    let xb = wrap(x0 + 1, w)
                    row[k] =
                        m[ya + xa] * (1 - dx) * (1 - dy) + m[ya + xb] * dx * (1 - dy) + m[yb + xa] * (1 - dx) * dy
                        + m[yb + xb] * dx * dy
                }
                prof[i] = NP.mean(row)
            }
        }
        // Energy concentration along log-radius: subtract a 5-tap moving average.
        var peak = 0.0
        for i in 0..<nR {
            var smooth = 0.0
            for j in max(0, i - 2)...min(nR - 1, i + 2) { smooth += prof[j] * 0.2 }
            let v = abs(prof[i] - smooth)
            if v.isNaN {
                peak = v
                break
            }
            if v > peak { peak = v }
        }
        let score = DSP.scoreFromStat(peak, center: 4.2, scale: 1.4)
        var extras = JSONObject()
        extras["logpolar_peak"] = .double(peak)
        let expl =
            "Fourier-Mellin log-polar peak=\(PyFormat.fixed(peak, 4)) (rotation/scale tolerant spectral bumps)."
        return DetectionResult(
            detector: name, score: score, confidence: 0.35, explanation: expl, extras: extras, tier: tier
        ).clamped()
    }
}

public struct BlockMultiscaleDetector: Detector {
    public let name = "block_multiscale"
    public let tier = "frequency"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DSP.toGray(image)
        let side = min(gray.height, gray.width)
        var scales = 0
        for bs in [8, 16, 32] where side >= bs * 2 { scales += 1 }
        if scales == 0 { return skip("too small for multi-scale blocks") }
        let res = DSP.highpassResidual(gray, ksize: 5)
        // Only the finest scale feeds the statistic; the coarser ones are just counted.
        let rows = gray.height / 8
        let cols = gray.width / 8
        var e0 = [Double](repeating: 0, count: rows * cols)
        var squares = [Double](repeating: 0, count: 8)
        res.data.withUnsafeBufferPointer { p in
            squares.withUnsafeMutableBufferPointer { sq in
                for i in 0..<rows {
                    for j in 0..<cols {
                        // NumPy reduces each block row on its own, then adds the rows up.
                        var acc = 0.0
                        for y in 0..<8 {
                            let src = (i * 8 + y) * gray.width + j * 8
                            for x in 0..<8 { sq[x] = p[src + x] * p[src + x] }
                            acc += NP.pairwise(UnsafePointer(sq.baseAddress!), 8)
                        }
                        e0[i * cols + j] = acc / 64.0
                    }
                }
            }
        }
        // Structured block energy can be a tiled mark.
        let spatialVar = NP.variance(e0) / (pow(NP.mean(e0), 2.0) + 1e-12)
        let score = DSP.scoreFromStat(spatialVar, center: 3.0, scale: 1.8)
        var extras = JSONObject()
        extras["energy_cv2"] = .double(spatialVar)
        extras["n_scales"] = .int(scales)
        let top = NP.max(e0) + 1e-9
        let heatmap = repeat8(e0.map { $0 / top }, rows: rows, cols: cols)
        let expl = "Multi-scale block residual energy CV^2=\(PyFormat.fixed(spatialVar, 3))."
        return DetectionResult(
            detector: name, score: score, confidence: 0.55, explanation: expl, heatmap: heatmap, extras: extras,
            tier: tier
        ).clamped()
    }
}
