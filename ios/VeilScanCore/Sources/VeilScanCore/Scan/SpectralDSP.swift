import Foundation

extension NP {
    /// `np.add.reduce` over a contiguous run of float32: the same pairwise scheme as the
    /// float64 one, carried out in single precision.
    static func pairwise(_ a: UnsafePointer<Float>, _ n: Int) -> Float {
        if n < 8 {
            var res: Float = -0.0
            for i in 0..<n { res += a[i] }
            return res
        }
        if n <= 128 {
            var r0 = a[0], r1 = a[1], r2 = a[2], r3 = a[3]
            var r4 = a[4], r5 = a[5], r6 = a[6], r7 = a[7]
            var i = 8
            let end = n - (n % 8)
            while i < end {
                r0 += a[i]
                r1 += a[i + 1]
                r2 += a[i + 2]
                r3 += a[i + 3]
                r4 += a[i + 4]
                r5 += a[i + 5]
                r6 += a[i + 6]
                r7 += a[i + 7]
                i += 8
            }
            var res = ((r0 + r1) + (r2 + r3)) + ((r4 + r5) + (r6 + r7))
            while i < n {
                res += a[i]
                i += 1
            }
            return res
        }
        var n2 = n / 2
        n2 -= n2 % 8
        return pairwise(a, n2) + pairwise(a + n2, n - n2)
    }

    /// `np.min` of a list: NaN if any element is NaN.
    static func min(_ a: [Double]) -> Double {
        var m = Double.infinity
        for v in a {
            if v.isNaN { return v }
            if v < m { m = v }
        }
        return m
    }
}

/// Transform-domain primitives of the frequency detectors: the 8x8 block DCT and the
/// FFT-based helpers of `veilscan.dsp`.
public enum SpectralDSP {
    // 0.5 * exp(-2 pi i k / 32) for k in 0...4, and exp(-2 pi i / 8), rounded to Float.
    private static let dctRe: [Float] = [0.5, 0.49039262533187866, 0.4619397521018982, 0.41573479771614075, 0.3535533845424652]
    private static let dctIm: [Float] = [
        -0.0, -0.09754516184329987, -0.19134171307086945, -0.27778512239456177, -0.3535533845424652,
    ]
    private static let sin45: Float = 0.7071067690849304

    /// a*b - c*d the way OpenCV's scalar kernel evaluates it when the compiler contracts
    /// the first product into a fused multiply-add.
    @inline(__always)
    private static func mulSub(_ a: Float, _ b: Float, _ c: Float, _ d: Float) -> Float {
        (-(c * d)).addingProduct(a, b)
    }

    /// a*b + c*d, with the first product fused.
    @inline(__always)
    private static func mulAdd(_ a: Float, _ b: Float, _ c: Float, _ d: Float) -> Float {
        (c * d).addingProduct(a, b)
    }

    /// One 8-point DCT-II, orthonormal, as OpenCV computes it: Makhoul's reordering into four
    /// complex points, a 4-point DFT, then a rotation by the quarter-sample twiddles.
    @inline(__always)
    private static func dct8(_ x: UnsafePointer<Float>, _ xStride: Int, _ out: UnsafeMutablePointer<Float>, _ outStride: Int) {
        let x0 = x[0], x1 = x[xStride], x2 = x[2 * xStride], x3 = x[3 * xStride]
        let x4 = x[4 * xStride], x5 = x[5 * xStride], x6 = x[6 * xStride], x7 = x[7 * xStride]
        // z0 = (x0, x2), z1 = (x4, x6), z2 = (x7, x5), z3 = (x3, x1)
        let t0r = x0 + x7, t0i = x2 + x5, t1r = x0 - x7, t1i = x2 - x5
        let t2r = x4 + x3, t2i = x6 + x1, t3r = x4 - x3, t3i = x6 - x1
        let re0 = t0r + t2r, im0 = t0i + t2i
        let re2 = t0r - t2r, im2 = t0i - t2i
        let re1 = t1r + t3i, im1 = t1i - t3r
        let re3 = t1r - t3i, im3 = t1i + t3r

        out[0] = ((re0 + im0) * dctRe[0]) * sin45
        out[4 * outStride] = (re0 - im0) * dctRe[4]

        let er = (re1 + re3) * 0.5, ei = (im1 - im3) * 0.5
        let or = (im1 + im3) * 0.5, oi = (re3 - re1) * 0.5
        let w = sin45
        let pr = mulSub(w, or, -w, oi)
        let pi = mulAdd(w, oi, -w, or)
        let xkr = er + pr, xki = ei + pi, xmr = er - pr, xmi = pi - ei
        out[outStride] = mulSub(xkr, dctRe[1], xki, dctIm[1])
        out[7 * outStride] = -mulAdd(xkr, dctIm[1], xki, dctRe[1])
        out[3 * outStride] = mulSub(xmr, dctRe[3], xmi, dctIm[3])
        out[5 * outStride] = -mulAdd(xmr, dctIm[3], xmi, dctRe[3])

        let ykr = re2, yki = -im2
        out[2 * outStride] = mulSub(ykr, dctRe[2], yki, dctIm[2])
        out[6 * outStride] = -mulAdd(ykr, dctIm[2], yki, dctRe[2])
    }

    /// `cv2.dct` of one 8x8 Float block, row-major, in place: rows first, then columns.
    ///
    /// This follows OpenCV's own transform operation for operation, including the fused
    /// multiply-adds of its x86-64 and arm64 builds. A build that routes 8x8 blocks to a
    /// vendor library instead (Intel IPP) differs from it in the last bits.
    public static func dct8x8(_ block: UnsafeMutablePointer<Float>) {
        withUnsafeTemporaryAllocation(of: Float.self, capacity: 64) { tmp in
            let t = tmp.baseAddress!
            for r in 0..<8 { dct8(block + 8 * r, 1, t + 8 * r, 1) }
            for c in 0..<8 { dct8(t + c, 8, block + c, 8) }
        }
    }

    /// `cv2.dct` of one 8x8 block given row-major.
    public static func dct8x8(_ block: [Float]) -> [Float] {
        precondition(block.count == 64, "block must be 8x8")
        var out = block
        out.withUnsafeMutableBufferPointer { dct8x8($0.baseAddress!) }
        return out
    }

    /// `np.abs(np.fft.fftshift(np.fft.fft2(gray - gray.mean())))`.
    public static func centeredMagnitude(_ gray: Plane) -> [Double] {
        let mean = NP.mean(gray.data)
        var x = gray.data
        for i in 0..<x.count { x[i] -= mean }
        return FFT.shiftedMagnitude2D(x, width: gray.width, height: gray.height)
    }

    /// Port of `dsp.fft_shift_mag`: log1p of the centered magnitude spectrum.
    public static func fftShiftMag(_ gray: Plane) -> Plane {
        var mag = centeredMagnitude(gray)
        for i in 0..<mag.count { mag[i] = log1p(mag[i]) }
        return Plane(width: gray.width, height: gray.height, data: mag)
    }

    /// Port of `dsp.radial_profile`: mean of `mag` over rings of integer radius around the center.
    public static func radialProfile(_ mag: [Double], width: Int, height: Int) -> [Double] {
        let cy = height / 2
        let cx = width / 2
        let dyMax = max(cy, height - 1 - cy)
        let dxMax = max(cx, width - 1 - cx)
        let rmax = Int(Double(dyMax * dyMax + dxMax * dxMax).squareRoot()) + 1
        var sums = [Double](repeating: 0, count: rmax)
        var counts = [Double](repeating: 0, count: rmax)
        mag.withUnsafeBufferPointer { m in
            for y in 0..<height {
                let dy2 = (y - cy) * (y - cy)
                let row = m.baseAddress! + y * width
                for x in 0..<width {
                    let r = Int(Double(dy2 + (x - cx) * (x - cx)).squareRoot())
                    sums[r] += row[x]
                    counts[r] += 1
                }
            }
        }
        for i in 0..<rmax { sums[i] /= max(counts[i], 1.0) }
        return sums
    }
}

/// The centered magnitude spectrum of the image most recently asked for. Three detectors
/// take the same spectrum of the same tile; this keeps it from being computed three times.
final class SpectrumCache: @unchecked Sendable {
    static let shared = SpectrumCache()

    private let lock = NSLock()
    private var image: Raster?
    private var magnitude: [Double] = []
    private var logMag: [Double] = []

    private func load(_ image: Raster, _ gray: Plane) {
        if let cached = self.image, cached == image { return }
        magnitude = SpectralDSP.centeredMagnitude(gray)
        logMag = []
        self.image = image
    }

    /// `SpectralDSP.centeredMagnitude(gray)`, where `gray` is the luma plane of `image`.
    func centeredMagnitude(of image: Raster, gray: Plane) -> [Double] {
        lock.lock()
        defer { lock.unlock() }
        load(image, gray)
        return magnitude
    }

    /// `SpectralDSP.fftShiftMag(gray).data`, where `gray` is the luma plane of `image`.
    func logMagnitude(of image: Raster, gray: Plane) -> [Double] {
        lock.lock()
        defer { lock.unlock() }
        load(image, gray)
        if logMag.isEmpty {
            logMag = magnitude
            for i in 0..<logMag.count { logMag[i] = log1p(logMag[i]) }
        }
        return logMag
    }

    func clear() {
        lock.lock()
        image = nil
        magnitude = []
        logMag = []
        lock.unlock()
    }
}
