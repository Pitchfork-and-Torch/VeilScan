import Foundation

/// Port of `veilscan.detectors.spatial`: classical spatial and statistical detectors.
public enum SpatialDetectors {
    public static let all: [any Detector] = [
        ChiSquareDetector(), RSAnalysisDetector(), SamplePairDetector(), BitplaneDetector(),
        HistogramDetector(), PatchworkDetector(),
    ]
}

/// Shared helpers for the pixel-domain detectors.
enum DetectorSupport {
    /// Round to the nearest 8-bit level.
    static func u8(_ plane: Plane) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: plane.data.count)
        plane.data.withUnsafeBufferPointer { p in
            out.withUnsafeMutableBufferPointer { o in
                for i in 0..<p.count {
                    let v = p[i].rounded(.toNearestOrEven)
                    o[i] = v <= 0 ? 0 : (v >= 255 ? 255 : UInt8(v))
                }
            }
        }
        return out
    }

    /// The image as three interleaved channels; gray is replicated, alpha is dropped.
    static func rgb(_ image: Raster) -> Raster {
        if image.channels == 3 { return image }
        let n = image.width * image.height
        var out = [UInt8](repeating: 0, count: n * 3)
        let c = image.channels
        for i in 0..<n {
            out[i * 3] = image.pixels[i * c]
            out[i * 3 + 1] = image.pixels[i * c + (c >= 3 ? 1 : 0)]
            out[i * 3 + 2] = image.pixels[i * c + (c >= 3 ? 2 : 0)]
        }
        return Raster(width: image.width, height: image.height, channels: 3, pixels: out)
    }

    static func histogram256(_ values: ArraySlice<UInt8>) -> [Int] {
        var hist = [Int](repeating: 0, count: 256)
        values.withUnsafeBufferPointer { p in
            hist.withUnsafeMutableBufferPointer { h in
                for v in p { h[Int(v)] += 1 }
            }
        }
        return hist
    }

    /// Entropy of the two-bin density histogram of a 0/1 plane, `entropy(plane, bins=2)`.
    static func binaryPlaneEntropy(ones: Int, total: Int) -> Double {
        // A constant plane puts every sample in the upper bin of a unit-wide range.
        let counts = (ones == 0 || ones == total) ? [0, total] : [total - ones, ones]
        return NP.entropyOfDensity(NP.density(counts: counts, edges: [0.0, 0.5, 1.0]))
    }

    /// `x / (percentile(x, 99) + 1e-9)` clipped to 0...1.
    static func normalizedHeatmap(_ values: [Double], width: Int, height: Int) -> Plane {
        let scale = NP.percentile(values, 99) + 1e-9
        var out = [Double](repeating: 0, count: values.count)
        for i in 0..<values.count { out[i] = NP.clip(values[i] / scale, 0.0, 1.0) }
        return Plane(width: width, height: height, data: out)
    }
}

// MARK: Chi-square

/// Westfeld-Pfitzmann chi-square test on LSB value pairs.
public struct ChiSquareDetector: Detector {
    public let name = "chi_square"
    public let tier = "fast"

    public init() {}

    static func pairs(_ values: ArraySlice<UInt8>) -> (p: Double, chi: Double, dof: Int) {
        let hist = DetectorSupport.histogram256(values)
        var chi = 0.0
        var dof = 0
        for k in 0..<128 {
            let n1 = Double(hist[2 * k])
            let n2 = Double(hist[2 * k + 1])
            let expected = 0.5 * (n1 + n2)
            if expected >= 5.0 {
                chi += ((n1 - expected) * (n1 - expected) + (n2 - expected) * (n2 - expected)) / expected
                dof += 1
            }
        }
        if dof < 2 { return (0.0, chi, dof) }
        return (Stats.chi2SF(chi, df: Double(dof)), chi, dof)
    }

    /// Sequential embedding equalizes the start of the raster first, so test prefixes.
    static func sequential(_ values: [UInt8]) -> (p: Double, fraction: Double) {
        let n = values.count
        if n < 512 {
            return (pairs(values[...]).p, 1.0)
        }
        var bestP = 0.0
        var bestFraction = 1.0
        for fraction in [0.10, 0.25, 0.50] {
            let count = Swift.max(2048, Int(Double(n) * fraction))
            if count >= n { continue }
            let r = pairs(values[0..<count])
            if r.dof >= 24 && r.p >= bestP {
                bestP = r.p
                bestFraction = fraction
            }
        }
        return (bestP, bestFraction)
    }

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let rgb = DetectorSupport.rgb(image)
        let gray = DetectorSupport.u8(DSP.toGray(rgb))
        var extras = JSONObject()
        var channelP = [Double]()
        var seqBest = 0.0
        var seqFraction = 1.0
        var redDOF = 0
        for (c, label) in ["r", "g", "b"].enumerated() {
            let u = rgb.plane(c)
            let r = ChiSquareDetector.pairs(u[...])
            channelP.append(r.p)
            extras["\(label)_p"] = .double(r.p)
            extras["\(label)_chi"] = .double(r.chi)
            extras["\(label)_dof"] = .int(r.dof)
            if c == 0 { redDOF = r.dof }
            let s = ChiSquareDetector.sequential(u)
            extras["\(label)_seq_p"] = .double(s.p)
            extras["\(label)_seq_frac"] = .double(s.fraction)
            if s.p >= seqBest {
                seqBest = s.p
                seqFraction = s.fraction
            }
        }
        let g = ChiSquareDetector.pairs(gray[...])
        extras["gray_p"] = .double(g.p)
        extras["gray_chi"] = .double(g.chi)
        extras["gray_dof"] = .int(g.dof)
        // The global RGB mean is the random-LSB statistic. A prefix only raises it when
        // the start of the raster is more equalized than the whole.
        let pGlobal = NP.mean(channelP)
        var p = pGlobal
        if seqFraction <= 0.25 && seqBest > pGlobal + 0.20 {
            p = 0.5 * pGlobal + 0.5 * seqBest
        }
        extras["p_global"] = .double(pGlobal)
        extras["p_sequential"] = .double(seqBest)
        extras["seq_best_frac"] = .double(seqFraction)
        let confidence = redDOF >= 20 ? 0.85 : 0.45
        let explanation =
            "Chi-square LSB pair test (Westfeld-Pfitzmann). "
            + "global p=\(PyFormat.fixed(pGlobal, 4)), sequential prefix p=\(PyFormat.fixed(seqBest, 4)) "
            + "at \(PyFormat.fixed(seqFraction * 100.0, 0))% (high => equalized even/odd bins)."
        return DetectionResult(
            detector: name, score: p, confidence: confidence, explanation: explanation, extras: extras,
            tier: tier
        ).clamped()
    }
}

// MARK: RS analysis

/// Fridrich-Goljan-Du regular/singular group analysis.
public struct RSAnalysisDetector: Detector {
    public let name = "rs_analysis"
    public let tier = "fast"

    public init() {}

    private struct Fractions {
        var rm: Double
        var sm: Double
        var rneg: Double
        var sneg: Double
    }

    /// Regular and singular group fractions under the mask [0, 1, 1, 0] and its negative.
    /// `flipLSB` analyzes the channel with every LSB inverted.
    private static func fractions(_ channel: [UInt8], flipLSB: Bool) -> Fractions {
        let groups = channel.count / 4
        var rm = 0
        var sm = 0
        var rneg = 0
        var sneg = 0
        let toggle: Int = flipLSB ? 1 : 0
        channel.withUnsafeBufferPointer { p in
            for g in 0..<groups {
                let a = Int(p[4 * g]) ^ toggle
                let b = Int(p[4 * g + 1]) ^ toggle
                let c = Int(p[4 * g + 2]) ^ toggle
                let d = Int(p[4 * g + 3]) ^ toggle
                let f0 = abs(b - a) + abs(c - b) + abs(d - c)
                let b1 = b ^ 1
                let c1 = c ^ 1
                let fp = abs(b1 - a) + abs(c1 - b1) + abs(d - c1)
                let b2 = ((b + 1) ^ 1) - 1
                let c2 = ((c + 1) ^ 1) - 1
                let fn = abs(b2 - a) + abs(c2 - b2) + abs(d - c2)
                if fp > f0 { rm += 1 } else if fp < f0 { sm += 1 }
                if fn > f0 { rneg += 1 } else if fn < f0 { sneg += 1 }
            }
        }
        // No complete group leaves 0/0, which is NaN as in the reference.
        let n = Double(groups)
        return Fractions(rm: Double(rm) / n, sm: Double(sm) / n, rneg: Double(rneg) / n, sneg: Double(sneg) / n)
    }

    /// Quadratic payload estimate and the R/S gap for one channel.
    static func payloadHat(_ channel: [UInt8]) -> (payload: Double, gap: Double) {
        let orig = fractions(channel, flipLSB: false)
        let fl = fractions(channel, flipLSB: true)
        let d0 = orig.rm - orig.sm
        let d1 = fl.rm - fl.sm
        let d2 = orig.rneg - orig.sneg
        let d3 = fl.rneg - fl.sneg
        let a = 2.0 * (d1 + d0)
        let b = d0 - d1 - d2 - d3
        let c = d3 - d0
        let linear = abs(d0 - d2) / (abs(d0) + abs(d2) + 1e-9)
        var p = linear
        if abs(a) >= 1e-12 {
            let disc = b * b - 4.0 * a * c
            if disc >= 0.0 {
                let root = disc.squareRoot()
                let minus = (-b - root) / (2.0 * a)
                let plus = (-b + root) / (2.0 * a)
                // Take the minus root when it lands in 0...1.
                if minus >= 0.0 && minus <= 1.0 {
                    p = minus
                } else if plus >= 0.0 && plus <= 1.0 {
                    p = plus
                }
            }
        }
        return (NP.clip(p, 0.0, 1.0), abs(d0 - d2))
    }

    /// Variance of the LSB plane per 8x8 block, scaled so a balanced block reads 1.
    static func lsbPlaneHeatmap(_ gray: [UInt8], width: Int, height: Int) -> Plane {
        var out = Plane(width: width, height: height)
        let bh = height - height % 8
        let bw = width - width % 8
        if bh < 8 || bw < 8 { return out }
        for by in stride(from: 0, to: bh, by: 8) {
            for bx in stride(from: 0, to: bw, by: 8) {
                var ones = 0
                for y in by..<(by + 8) {
                    for x in bx..<(bx + 8) { ones += Int(gray[y * width + x] & 1) }
                }
                // Population variance of 64 zero/one samples, times 4.
                let v = NP.clip(Double(ones * (64 - ones)) / 4096.0 * 4.0, 0.0, 1.0)
                for y in by..<(by + 8) {
                    for x in bx..<(bx + 8) { out.data[y * width + x] = v }
                }
            }
        }
        return out
    }

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let rgb = DetectorSupport.rgb(image)
        let gray = DetectorSupport.u8(DSP.toGray(rgb))
        var channels: [(String, [UInt8])] = [("gray", gray)]
        for (c, label) in ["r", "g", "b"].enumerated() { channels.append((label, rgb.plane(c))) }
        var extras = JSONObject()
        var hats = [Double]()
        var grayGap = 0.0
        for (label, channel) in channels {
            let r = RSAnalysisDetector.payloadHat(channel)
            hats.append(r.payload)
            extras["\(label)_payload_hat"] = .double(r.payload)
            extras["\(label)_gap"] = .double(r.gap)
            if label == "gray" { grayGap = r.gap }
        }
        let pHat = NP.max(hats)
        extras["payload_hat"] = .double(pHat)
        extras["gap"] = .double(grayGap)
        // The quadratic estimate saturates on some covers; detection uses the gap.
        let score = DSP.scoreFromStat(grayGap, center: 0.04, scale: 0.06)
        let explanation =
            "RS analysis (Fridrich 2001). gap=\(PyFormat.fixed(grayGap, 4)), "
            + "quadratic payload hat=\(PyFormat.fixed(pHat, 3))."
        let heatmap = RSAnalysisDetector.lsbPlaneHeatmap(gray, width: rgb.width, height: rgb.height)
        return DetectionResult(
            detector: name, score: score, confidence: 0.82, explanation: explanation, heatmap: heatmap,
            extras: extras, tier: tier
        ).clamped()
    }
}

// MARK: Sample pairs

/// Dumitrescu-style directed pair counts on {2k, 2k+1} families.
public struct SamplePairDetector: Detector {
    public let name = "sample_pairs"
    public let tier = "fast"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let rgb = DetectorSupport.rgb(image)
        let w = rgb.width
        let h = rgb.height
        if w < 3 || h < 3 { return skip("image too small for sample pairs") }
        let gray = DetectorSupport.u8(DSP.toGray(rgb))
        var nX = 0
        var nW = 0
        var nV = 0
        gray.withUnsafeBufferPointer { p in
            func count(_ u: Int, _ v: Int) {
                let lo = Swift.min(u, v)
                let hi = Swift.max(u, v)
                if hi == lo + 1 && lo % 2 == 0 { nX += 1 }
                if u % 2 == 0 && v == u + 1 { nW += 1 }
                if u % 2 == 1 && v == u - 1 { nV += 1 }
            }
            for y in 0..<h {
                for x in 0..<(w - 1) { count(Int(p[y * w + x]), Int(p[y * w + x + 1])) }
            }
            for y in 0..<(h - 1) {
                for x in 0..<w { count(Int(p[y * w + x]), Int(p[(y + 1) * w + x])) }
            }
        }
        let imbalance = nX > 0 ? Double(abs(nW - nV)) / (Double(nX) + 1e-9) : 0.0
        // Full random LSB drives W and V to X/2 each, so the imbalance goes to 0.
        let pHat = nX >= 20 ? NP.clip(1.0 - 2.0 * imbalance, 0.0, 1.0) : 0.0
        var extras = JSONObject()
        extras["n_w"] = .double(Double(nW))
        extras["n_v"] = .double(Double(nV))
        extras["n_x"] = .int(nX)
        extras["payload_hat"] = .double(pHat)
        extras["pair_imbalance"] = .double(imbalance)
        let score = DSP.scoreFromStat(pHat, center: 0.12, scale: 0.14)
        let confidence = nX >= 80 ? 0.78 : 0.45
        let explanation =
            "Sample pair analysis (Dumitrescu). payload hat=\(PyFormat.fixed(pHat, 3)), "
            + "|W-V|/X=\(PyFormat.fixed(imbalance, 3)) (LSB mixing equalizes directed {2k,2k+1} pairs)."
        return DetectionResult(
            detector: name, score: score, confidence: confidence, explanation: explanation, extras: extras,
            tier: tier
        ).clamped()
    }
}

// MARK: Bit planes

/// Entropy of each bit plane; payloads flatten the LSB plane.
public struct BitplaneDetector: Detector {
    public let name = "bitplane"
    public let tier = "fast"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let rgb = DetectorSupport.rgb(image)
        let n = rgb.width * rgb.height
        let gray = DetectorSupport.u8(DSP.toGray(rgb))
        var extras = JSONObject()
        var msbEntropy = 0.0
        for b in 0..<8 {
            var ones = 0
            for v in gray { ones += Int((v >> UInt8(b)) & 1) }
            let e = DetectorSupport.binaryPlaneEntropy(ones: ones, total: n)
            extras["gray_b\(b)"] = .double(e)
            if b == 7 { msbEntropy = e }
        }
        var channelLSB = [Double]()
        for (c, label) in ["r", "g", "b"].enumerated() {
            var ones = 0
            for i in 0..<n { ones += Int(rgb.pixels[i * 3 + c] & 1) }
            let e = DetectorSupport.binaryPlaneEntropy(ones: ones, total: n)
            extras["\(label)_lsb"] = .double(e)
            channelLSB.append(e)
        }
        let lsbEntropy = NP.mean(channelLSB)
        let score = DSP.scoreFromStat(lsbEntropy, center: 0.97, scale: 0.04)
        let explanation =
            "Bit-plane entropy. RGB LSB H=\(PyFormat.fixed(lsbEntropy, 3)) bit, "
            + "gray MSB H=\(PyFormat.fixed(msbEntropy, 3)). Payloads flatten the LSB plane."
        var heatmap = Plane(width: rgb.width, height: rgb.height)
        for i in 0..<n { heatmap.data[i] = Double(rgb.pixels[i * 3] & 1) }
        return DetectionResult(
            detector: name, score: score, confidence: 0.72, explanation: explanation, heatmap: heatmap,
            extras: extras, tier: tier
        ).clamped()
    }
}

// MARK: Histogram

/// Even/odd histogram comb; LSB mixing shrinks the gaps between paired bins.
public struct HistogramDetector: Detector {
    public let name = "histogram"
    public let tier = "fast"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DetectorSupport.u8(DSP.toGray(DetectorSupport.rgb(image)))
        let hist = DetectorSupport.histogram256(gray[...])
        var pairSum = [Double](repeating: 0, count: 128)
        var rel = [Double](repeating: 0, count: 128)
        for k in 0..<128 {
            let even = Double(hist[2 * k])
            let odd = Double(hist[2 * k + 1])
            pairSum[k] = even + odd + 1e-9
            rel[k] = abs(even - odd) / pairSum[k]
        }
        let cutoff = NP.mean(pairSum) * 0.2
        var populated = [Double]()
        for k in 0..<128 where pairSum[k] > cutoff { populated.append(rel[k]) }
        let gap = populated.isEmpty ? NP.mean(rel) : NP.mean(populated)
        let score = DSP.scoreFromStat(gap, center: 0.12, scale: 0.08, invert: true)
        var extras = JSONObject()
        extras["even_odd_gap"] = .double(gap)
        let explanation =
            "Histogram even/odd comb gap=\(PyFormat.fixed(gap, 4)) (small => LSB-style equalization)."
        return DetectionResult(
            detector: name, score: score, confidence: 0.7, explanation: explanation, extras: extras, tier: tier
        ).clamped()
    }
}

// MARK: Patchwork

/// Keyless pair-mean statistic against a permutation null.
public struct PatchworkDetector: Detector {
    public let name = "patchwork"
    public let tier = "fast"

    public init() {}

    public struct PermutationNull: Sendable {
        public var observed: Double
        public var nullMean: Double
        public var nullSD: Double
        public var z: Double
        public var pairs: Int
        public var permutations: Int
    }

    /// Mean difference over a public pairing drawn from the image size, compared with the
    /// same difference on shuffled pixels. The pairing is public, so the test needs no key.
    public static func permutationNull(
        _ gray: Plane, pairs requested: Int = 4000, permutations: Int = 24, seed: Int = 20_260_822
    ) -> PermutationNull {
        let flat = gray.data
        let n = flat.count
        let pairs = Swift.min(Swift.max(requested, 32), n / 4)
        var rng = NumPyRandom(seed: UInt64(seed + n))
        let idx = rng.permutation(n)
        let a = Array(idx[0..<pairs])
        let b = Array(idx[pairs..<(2 * pairs)])
        var bufA = [Double](repeating: 0, count: pairs)
        var bufB = [Double](repeating: 0, count: pairs)
        func meanDifference(_ values: [Double]) -> Double {
            values.withUnsafeBufferPointer { v in
                for i in 0..<pairs {
                    bufA[i] = v[a[i]]
                    bufB[i] = v[b[i]]
                }
            }
            return NP.mean(bufA) - NP.mean(bufB)
        }
        let observed = meanDifference(flat)
        var null = [Double](repeating: 0, count: permutations)
        var shuffled = flat
        for i in 0..<permutations {
            // Each draw shuffles a fresh copy of the pixels, not the previous shuffle.
            shuffled.withUnsafeMutableBufferPointer { dst in
                flat.withUnsafeBufferPointer { src in
                    for k in 0..<n { dst[k] = src[k] }
                }
            }
            rng.shuffle(&shuffled)
            null[i] = meanDifference(shuffled)
        }
        let mu = NP.mean(null)
        let sd = NP.std(null) + 1e-12
        let z = abs(observed - mu) / sd
        return PermutationNull(
            observed: observed, nullMean: mu, nullSD: sd, z: z, pairs: pairs, permutations: permutations)
    }

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DSP.toGray(DetectorSupport.rgb(image))
        let null = PatchworkDetector.permutationNull(gray)
        var extras = JSONObject()
        extras["s_obs"] = .double(null.observed)
        extras["null_mean"] = .double(null.nullMean)
        extras["null_sd"] = .double(null.nullSD)
        extras["z"] = .double(null.z)
        extras["n_pairs"] = .double(Double(null.pairs))
        extras["n_perm"] = .double(Double(null.permutations))

        // The adjacent-difference peak ratio is a diagnostic, not the score.
        let w = gray.width
        let h = gray.height
        var dx = [Double](repeating: 0, count: h * Swift.max(w - 1, 0))
        if w > 1 {
            for y in 0..<h {
                for x in 0..<(w - 1) {
                    dx[y * (w - 1) + x] = gray.data[y * w + x + 1] - gray.data[y * w + x]
                }
            }
        }
        let counts = NP.histogram(dx, bins: 65, range: (-32.0, 32.0))
        let hist = NP.density(counts: counts.counts, edges: counts.edges)
        let mid = hist.count / 2
        let center = NP.sum(hist[(mid - 2)..<(mid + 3)])
        let shoulders = NP.sum(hist[(mid - 8)..<(mid - 3)]) + NP.sum(hist[(mid + 3)..<(mid + 8)])
        extras["diff_peak_ratio"] = .double(center / (shoulders + 1e-12))

        let score = DSP.scoreFromStat(null.z, center: 2.2, scale: 1.1)
        let explanation =
            "Patchwork pair-mean permutation null z=\(PyFormat.fixed(null.z, 2)). "
            + "Keyless; secret pairings stay weak."
        return DetectionResult(
            detector: name, score: score, confidence: 0.4, explanation: explanation, extras: extras, tier: tier
        ).clamped()
    }
}
