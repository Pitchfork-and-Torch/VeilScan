import Foundation

/// Port of `veilscan.dsp`: signal-processing primitives shared by the detectors.
///
/// The spectrum helpers (`fft_shift_mag`, `radial_profile`) live with the FFT.
public enum DSP {
    // MARK: Scoring

    /// Logistic function with the argument clipped to `lo...hi`.
    public static func sigmoid(_ x: Double, lo: Double = -30.0, hi: Double = 30.0) -> Double {
        let z = NP.clip(x, lo, hi)
        return 1.0 / (1.0 + exp(-z))
    }

    /// Map a statistic to 0...1 around `center`; `invert` makes small values score high.
    public static func scoreFromStat(
        _ stat: Double, center: Double, scale: Double, invert: Bool = false
    ) -> Double {
        var z = (stat - center) / Swift.max(scale, 1e-9)
        if invert { z = -z }
        return sigmoid(z)
    }

    // MARK: Color

    /// One channel of a raster as float64.
    public static func channel(_ image: Raster, _ c: Int) -> Plane {
        let n = image.width * image.height
        let step = image.channels
        var out = [Double](repeating: 0, count: n)
        image.pixels.withUnsafeBufferPointer { p in
            out.withUnsafeMutableBufferPointer { o in
                var src = c
                for i in 0..<n {
                    o[i] = Double(p[src])
                    src += step
                }
            }
        }
        return Plane(width: image.width, height: image.height, data: out)
    }

    /// Luma `0.299 R + 0.587 G + 0.114 B`. A one-channel raster is returned as is.
    public static func toGray(_ image: Raster) -> Plane {
        if image.channels < 3 { return channel(image, 0) }
        let n = image.width * image.height
        let step = image.channels
        var out = [Double](repeating: 0, count: n)
        image.pixels.withUnsafeBufferPointer { p in
            out.withUnsafeMutableBufferPointer { o in
                for i in 0..<n {
                    let r = Double(p[i * step])
                    let g = Double(p[i * step + 1])
                    let b = Double(p[i * step + 2])
                    o[i] = 0.299 * r + 0.587 * g + 0.114 * b
                }
            }
        }
        return Plane(width: image.width, height: image.height, data: out)
    }

    /// Samples scaled to 0...1, interleaved like the raster. An image whose largest
    /// sample is 0 or 1 is taken to be in that range already.
    public static func toFloat01(_ image: Raster) -> [Double] {
        var peak: UInt8 = 0
        for v in image.pixels where v > peak { peak = v }
        var out = [Double](repeating: 0, count: image.pixels.count)
        if peak > 1 {
            for i in 0..<out.count { out[i] = Double(image.pixels[i]) / 255.0 }
        } else {
            for i in 0..<out.count { out[i] = Double(image.pixels[i]) }
        }
        return out
    }

    /// Full-range BT.601 Y, Cb, Cr.
    public static func rgbToYCbCr(_ image: Raster) -> (y: Plane, cb: Plane, cr: Plane) {
        precondition(image.channels >= 3, "need RGB")
        let n = image.width * image.height
        let step = image.channels
        var y = [Double](repeating: 0, count: n)
        var cb = [Double](repeating: 0, count: n)
        var cr = [Double](repeating: 0, count: n)
        image.pixels.withUnsafeBufferPointer { p in
            for i in 0..<n {
                let r = Double(p[i * step])
                let g = Double(p[i * step + 1])
                let b = Double(p[i * step + 2])
                y[i] = 0.299 * r + 0.587 * g + 0.114 * b
                cb[i] = 128.0 - 0.168736 * r - 0.331264 * g + 0.5 * b
                cr[i] = 128.0 + 0.5 * r - 0.418688 * g - 0.081312 * b
            }
        }
        let w = image.width
        let h = image.height
        return (Plane(width: w, height: h, data: y), Plane(width: w, height: h, data: cb),
                Plane(width: w, height: h, data: cr))
    }

    /// 8-bit HSV as float64 planes: H in 0..<180, S and V in 0...255.
    public static func rgbToHSV(_ image: Raster) -> (h: Plane, s: Plane, v: Plane) {
        precondition(image.channels >= 3, "need RGB")
        var source = image
        var peak: UInt8 = 0
        for v in image.pixels where v > peak { peak = v }
        if peak <= 1 {
            // Already in 0...1, so a sample of 1 is full scale.
            for i in 0..<source.pixels.count where source.pixels[i] == 1 { source.pixels[i] = 255 }
        }
        let hsv = CVCompat.rgbToHSV8(source)
        return (channel(hsv, 0), channel(hsv, 1), channel(hsv, 2))
    }

    // MARK: Blocks and wavelets

    /// Non-overlapping `blockHeight` x `blockWidth` tiles, row-major over the tile grid,
    /// each tile row-major. Rows and columns that do not fill a tile are dropped.
    public static func blockView(
        _ plane: Plane, blockHeight: Int, blockWidth: Int
    ) -> (rows: Int, cols: Int, blocks: [[Double]]) {
        let rows = plane.height / blockHeight
        let cols = plane.width / blockWidth
        var blocks = [[Double]]()
        blocks.reserveCapacity(rows * cols)
        for by in 0..<rows {
            for bx in 0..<cols {
                var block = [Double](repeating: 0, count: blockHeight * blockWidth)
                for y in 0..<blockHeight {
                    let src = (by * blockHeight + y) * plane.width + bx * blockWidth
                    for x in 0..<blockWidth {
                        block[y * blockWidth + x] = plane.data[src + x]
                    }
                }
                blocks.append(block)
            }
        }
        return (rows, cols, blocks)
    }

    /// One-level 2D Haar transform. Returns LL, LH, HL, HH; an odd last row or column is dropped.
    public static func haarDWT2(_ plane: Plane) -> (ll: Plane, lh: Plane, hl: Plane, hh: Plane) {
        let h2 = plane.height / 2
        let w2 = plane.width / 2
        let root2 = (2.0).squareRoot()
        var ll = [Double](repeating: 0, count: h2 * w2)
        var lh = ll
        var hl = ll
        var hh = ll
        plane.data.withUnsafeBufferPointer { p in
            let w = plane.width
            for y in 0..<h2 {
                let top = 2 * y * w
                let bottom = top + w
                for x in 0..<w2 {
                    let s0 = (p[top + 2 * x] + p[top + 2 * x + 1]) / root2
                    let d0 = (p[top + 2 * x] - p[top + 2 * x + 1]) / root2
                    let s1 = (p[bottom + 2 * x] + p[bottom + 2 * x + 1]) / root2
                    let d1 = (p[bottom + 2 * x] - p[bottom + 2 * x + 1]) / root2
                    let i = y * w2 + x
                    ll[i] = (s0 + s1) / root2
                    hl[i] = (s0 - s1) / root2
                    lh[i] = (d0 + d1) / root2
                    hh[i] = (d0 - d1) / root2
                }
            }
        }
        return (Plane(width: w2, height: h2, data: ll), Plane(width: w2, height: h2, data: lh),
                Plane(width: w2, height: h2, data: hl), Plane(width: w2, height: h2, data: hh))
    }

    // MARK: Residuals

    /// The plane minus its Gaussian blur.
    public static func highpassResidual(_ gray: Plane, ksize: Int = 5) -> Plane {
        let blur = CVCompat.gaussianBlur(gray, ksize: ksize, sigma: 0)
        var out = gray
        for i in 0..<out.data.count { out.data[i] = gray.data[i] - blur.data[i] }
        return out
    }

    private static let kvKernel: [Double] = [
        -1, 2, -2, 2, -1,
        2, -6, 8, -6, 2,
        -2, 8, -12, 8, -2,
        2, -6, 8, -6, 2,
        -1, 2, -2, 2, -1,
    ]

    /// KV high-pass used in SRM-like residual analysis.
    public static func kvResidual(_ gray: Plane) -> Plane {
        CVCompat.filter2D(gray, kernel: kvKernel, kernelWidth: 5, kernelHeight: 5, border: .reflect)
    }

    // MARK: Statistics

    /// Differential entropy estimate from a density histogram over the data range.
    public static func entropy(_ x: [Double], bins: Int = 256) -> Double {
        let h = NP.histogram(x, bins: bins)
        return NP.entropyOfDensity(NP.density(counts: h.counts, edges: h.edges))
    }

    /// Excess kurtosis.
    public static func kurtosis(_ x: [Double]) -> Double {
        let mean = NP.mean(x)
        var work = [Double](repeating: 0, count: x.count)
        for i in 0..<x.count {
            let z = x[i] - mean
            work[i] = z * z
        }
        let m2 = NP.mean(work) + 1e-12
        // The reference raises to the fourth power with pow, which is not z*z*z*z in the last bit.
        for i in 0..<x.count { work[i] = pow(x[i] - mean, 4.0) }
        let m4 = NP.mean(work)
        return m4 / pow(m2, 2.0) - 3.0
    }

    public static func skewness(_ x: [Double]) -> Double {
        let mean = NP.mean(x)
        var work = [Double](repeating: 0, count: x.count)
        for i in 0..<x.count {
            let z = x[i] - mean
            work[i] = z * z
        }
        let m2 = NP.mean(work) + 1e-12
        for i in 0..<x.count { work[i] = pow(x[i] - mean, 3.0) }
        let m3 = NP.mean(work)
        return m3 / pow(m2, 1.5)
    }

    /// Higher means less Laplacian (more structured, or extra energy).
    public static func laplacianNegLogLike(_ coeff: [Double]) -> Double {
        let z = coeff.filter { $0.isFinite }
        if z.count < 16 { return 0.0 }
        let median = NP.median(z)
        var dev = [Double](repeating: 0, count: z.count)
        for i in 0..<z.count { dev[i] = abs(z[i] - median) }
        let meanDev = NP.mean(dev)
        let b = meanDev + 1e-12
        let nll = log(2.0 * b) + meanDev / b
        let gaussNLL = 0.5 * log(2.0 * Double.pi * (NP.variance(z) + 1e-12)) + 0.5
        return nll - gaussNLL
    }

    /// 8x8 grid discontinuity relative to all 1-pixel steps. JPEG roundtrips raise it.
    public static func jpegBlockiness(_ image: Raster) -> Double {
        let g = toGray(image)
        let w = g.width
        let h = g.height
        if h < 24 || w < 24 { return 0.0 }
        var dx = [Double](repeating: 0, count: h * (w - 1))
        var dy = [Double](repeating: 0, count: (h - 1) * w)
        g.data.withUnsafeBufferPointer { p in
            for y in 0..<h {
                for x in 0..<(w - 1) {
                    dx[y * (w - 1) + x] = abs(p[y * w + x + 1] - p[y * w + x])
                }
            }
            for y in 0..<(h - 1) {
                for x in 0..<w {
                    dy[y * w + x] = abs(p[(y + 1) * w + x] - p[y * w + x])
                }
            }
        }
        let step = NP.mean(dx) + NP.mean(dy) + 1e-12

        let edgeCols = (w - 1) / 8
        var onGridX = [Double](repeating: 0, count: h * edgeCols)
        for y in 0..<h {
            for k in 0..<edgeCols {
                onGridX[y * edgeCols + k] = dx[y * (w - 1) + 7 + 8 * k]
            }
        }
        let bx = NP.sumView(onGridX, rows: h, cols: edgeCols, contiguous: (w - 1) % 8 == 0)
            / Double(onGridX.count)

        let edgeRows = (h - 1) / 8
        var onGridY = [Double](repeating: 0, count: edgeRows * w)
        for k in 0..<edgeRows {
            for x in 0..<w {
                onGridY[k * w + x] = dy[(7 + 8 * k) * w + x]
            }
        }
        let by = NP.sumView(onGridY, rows: edgeRows, cols: w, contiguous: edgeRows == 1)
            / Double(onGridY.count)
        return (bx + by) / step
    }

    /// Pixel-domain JPEG cue.
    public static func jpegLike(_ image: Raster, threshold: Double = 1.10) -> Bool {
        jpegBlockiness(image) >= threshold
    }
}
