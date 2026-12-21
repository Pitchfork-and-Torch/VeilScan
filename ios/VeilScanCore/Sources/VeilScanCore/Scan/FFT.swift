import Foundation

/// Complex discrete Fourier transform of one length, in Double.
///
/// Same convention as `numpy.fft.fft`: X[k] = sum over j of x[j] * exp(-2 pi i j k / n), unscaled.
/// Lengths whose prime factors are all small run as a mixed-radix transform; any other length
/// runs as a chirp-z (Bluestein) transform on a power of two.
public final class FFTPlan: @unchecked Sendable {
    public let n: Int

    /// Largest prime factor handled by the direct butterflies.
    static let maxDirectPrime = 31

    /// (radix, remaining length) per stage.
    private let factors: [Int]
    /// exp(-2 pi i k / n), interleaved (re, im), k in 0..<n.
    private let twiddles: [Double]
    private let largestRadix: Int

    private let chirpLength: Int
    private let chirpPlan: FFTPlan?
    /// exp(-i pi k^2 / n), interleaved.
    private let chirp: [Double]
    /// Transform of the conjugate chirp laid out circularly on `chirpLength` points.
    private let chirpSpectrum: [Double]

    /// Scratch for one thread. Reuse it across calls of the same plan.
    public final class Workspace {
        var a: [Double]
        var b: [Double]
        var radix: [Double]

        init(chirpLength: Int, largestRadix: Int) {
            a = [Double](repeating: 0, count: 2 * chirpLength)
            b = [Double](repeating: 0, count: 2 * chirpLength)
            radix = [Double](repeating: 0, count: 2 * max(largestRadix, 1))
        }
    }

    public init(_ n: Int) {
        precondition(n >= 1, "FFT length must be positive")
        self.n = n
        var facs: [Int] = []
        var rest = n
        var p = 4
        var largest = 1
        let limit = Int(Double(n).squareRoot())
        while rest > 1 {
            while rest % p != 0 {
                switch p {
                case 4: p = 2
                case 2: p = 3
                default: p += 2
                }
                if p > limit { p = rest }
            }
            rest /= p
            facs.append(p)
            facs.append(rest)
            largest = max(largest, p)
        }
        if largest <= FFTPlan.maxDirectPrime {
            factors = facs
            largestRadix = largest
            var tw = [Double](repeating: 0, count: 2 * n)
            for k in 0..<n {
                let (c, s) = FFTPlan.unitRoot(k, n)
                tw[2 * k] = c
                tw[2 * k + 1] = s
            }
            twiddles = tw
            chirpLength = 0
            chirpPlan = nil
            chirp = []
            chirpSpectrum = []
        } else {
            factors = []
            largestRadix = 1
            twiddles = []
            var m = 1
            while m < 2 * n - 1 { m <<= 1 }
            chirpLength = m
            let inner = FFTPlan(m)
            chirpPlan = inner
            var c = [Double](repeating: 0, count: 2 * n)
            for k in 0..<n {
                // k^2 mod 2n keeps the angle exact for any k.
                let (re, im) = FFTPlan.unitRoot((k * k) % (2 * n), 2 * n)
                c[2 * k] = re
                c[2 * k + 1] = im
            }
            chirp = c
            var b = [Double](repeating: 0, count: 2 * m)
            b[0] = c[0]
            b[1] = -c[1]
            for k in 1..<n {
                b[2 * k] = c[2 * k]
                b[2 * k + 1] = -c[2 * k + 1]
                b[2 * (m - k)] = c[2 * k]
                b[2 * (m - k) + 1] = -c[2 * k + 1]
            }
            var spectrum = [Double](repeating: 0, count: 2 * m)
            let ws = inner.makeWorkspace()
            b.withUnsafeBufferPointer { src in
                spectrum.withUnsafeMutableBufferPointer { dst in
                    inner.forward(src.baseAddress!, dst.baseAddress!, ws)
                }
            }
            chirpSpectrum = spectrum
        }
    }

    public func makeWorkspace() -> Workspace {
        Workspace(chirpLength: chirpLength, largestRadix: largestRadix)
    }

    /// exp(-2 pi i k / n). The angle is folded into the first octant in integer arithmetic,
    /// so sine and cosine are only ever evaluated on [0, pi/4].
    static func unitRoot(_ k: Int, _ n: Int) -> (Double, Double) {
        let eighths = 8 * (k % n)
        let octant = eighths / n
        let rem = eighths - octant * n
        let frac = (octant & 1) == 1 ? n - rem : rem
        let x = (Double(frac) / Double(n)) * (Double.pi / 4)
        let c = cos(x)
        let s = sin(x)
        switch octant {
        case 0: return (c, -s)
        case 1: return (s, -c)
        case 2: return (-s, -c)
        case 3: return (-c, -s)
        case 4: return (-c, s)
        case 5: return (-s, c)
        case 6: return (s, c)
        default: return (c, s)
        }
    }

    /// Transform `n` complex samples, interleaved (re, im). `input` and `output` must not overlap.
    public func forward(_ input: UnsafePointer<Double>, _ output: UnsafeMutablePointer<Double>, _ ws: Workspace) {
        if n == 1 {
            output[0] = input[0]
            output[1] = input[1]
            return
        }
        if let inner = chirpPlan {
            bluestein(input, output, inner, ws)
            return
        }
        factors.withUnsafeBufferPointer { fac in
            twiddles.withUnsafeBufferPointer { tw in
                ws.radix.withUnsafeMutableBufferPointer { scratch in
                    work(output, input, 1, fac.baseAddress!, tw.baseAddress!, scratch.baseAddress!)
                }
            }
        }
    }

    private func bluestein(
        _ input: UnsafePointer<Double>, _ output: UnsafeMutablePointer<Double>, _ inner: FFTPlan, _ ws: Workspace
    ) {
        let m = chirpLength
        let innerWS = inner.makeWorkspace()
        chirp.withUnsafeBufferPointer { c in
            chirpSpectrum.withUnsafeBufferPointer { bs in
                ws.a.withUnsafeMutableBufferPointer { a in
                    ws.b.withUnsafeMutableBufferPointer { b in
                        let ap = a.baseAddress!
                        let bp = b.baseAddress!
                        for k in 0..<n {
                            let xr = input[2 * k]
                            let xi = input[2 * k + 1]
                            let cr = c[2 * k]
                            let ci = c[2 * k + 1]
                            ap[2 * k] = xr * cr - xi * ci
                            ap[2 * k + 1] = xr * ci + xi * cr
                        }
                        for k in 2 * n..<2 * m { ap[k] = 0 }
                        inner.forward(ap, bp, innerWS)
                        // Product with the chirp spectrum, conjugated so that a second
                        // forward transform acts as the inverse.
                        for k in 0..<m {
                            let xr = bp[2 * k]
                            let xi = bp[2 * k + 1]
                            let yr = bs[2 * k]
                            let yi = bs[2 * k + 1]
                            ap[2 * k] = xr * yr - xi * yi
                            ap[2 * k + 1] = -(xr * yi + xi * yr)
                        }
                        inner.forward(ap, bp, innerWS)
                        let scale = 1.0 / Double(m)
                        for k in 0..<n {
                            let vr = bp[2 * k] * scale
                            let vi = -bp[2 * k + 1] * scale
                            let cr = c[2 * k]
                            let ci = c[2 * k + 1]
                            output[2 * k] = vr * cr - vi * ci
                            output[2 * k + 1] = vr * ci + vi * cr
                        }
                    }
                }
            }
        }
    }

    private func work(
        _ out: UnsafeMutablePointer<Double>, _ f: UnsafePointer<Double>, _ fstride: Int,
        _ fac: UnsafePointer<Int>, _ tw: UnsafePointer<Double>, _ scratch: UnsafeMutablePointer<Double>
    ) {
        let p = fac[0]
        let m = fac[1]
        if m == 1 {
            var src = f
            for k in 0..<p {
                out[2 * k] = src[0]
                out[2 * k + 1] = src[1]
                src += 2 * fstride
            }
        } else {
            var src = f
            for k in 0..<p {
                work(out + 2 * k * m, src, fstride * p, fac + 2, tw, scratch)
                src += 2 * fstride
            }
        }
        switch p {
        case 2: butterfly2(out, fstride, m, tw)
        case 3: butterfly3(out, fstride, m, tw)
        case 4: butterfly4(out, fstride, m, tw)
        case 5: butterfly5(out, fstride, m, tw)
        default: butterflyGeneric(out, fstride, m, p, tw, scratch)
        }
    }

    @inline(__always)
    private func butterfly2(_ out: UnsafeMutablePointer<Double>, _ fstride: Int, _ m: Int, _ tw: UnsafePointer<Double>) {
        var a = out
        var b = out + 2 * m
        var t = tw
        for _ in 0..<m {
            let tr = b[0] * t[0] - b[1] * t[1]
            let ti = b[0] * t[1] + b[1] * t[0]
            b[0] = a[0] - tr
            b[1] = a[1] - ti
            a[0] += tr
            a[1] += ti
            a += 2
            b += 2
            t += 2 * fstride
        }
    }

    @inline(__always)
    private func butterfly4(_ out: UnsafeMutablePointer<Double>, _ fstride: Int, _ m: Int, _ tw: UnsafePointer<Double>) {
        var f0 = out
        var f1 = out + 2 * m
        var f2 = out + 4 * m
        var f3 = out + 6 * m
        var t1 = tw
        var t2 = tw
        var t3 = tw
        for _ in 0..<m {
            let s0r = f1[0] * t1[0] - f1[1] * t1[1]
            let s0i = f1[0] * t1[1] + f1[1] * t1[0]
            let s1r = f2[0] * t2[0] - f2[1] * t2[1]
            let s1i = f2[0] * t2[1] + f2[1] * t2[0]
            let s2r = f3[0] * t3[0] - f3[1] * t3[1]
            let s2i = f3[0] * t3[1] + f3[1] * t3[0]
            let s5r = f0[0] - s1r
            let s5i = f0[1] - s1i
            let a0r = f0[0] + s1r
            let a0i = f0[1] + s1i
            let s3r = s0r + s2r
            let s3i = s0i + s2i
            let s4r = s0r - s2r
            let s4i = s0i - s2i
            f2[0] = a0r - s3r
            f2[1] = a0i - s3i
            f0[0] = a0r + s3r
            f0[1] = a0i + s3i
            f1[0] = s5r + s4i
            f1[1] = s5i - s4r
            f3[0] = s5r - s4i
            f3[1] = s5i + s4r
            f0 += 2
            f1 += 2
            f2 += 2
            f3 += 2
            t1 += 2 * fstride
            t2 += 4 * fstride
            t3 += 6 * fstride
        }
    }

    @inline(__always)
    private func butterfly3(_ out: UnsafeMutablePointer<Double>, _ fstride: Int, _ m: Int, _ tw: UnsafePointer<Double>) {
        let epi3i = tw[2 * fstride * m + 1]
        var f0 = out
        var f1 = out + 2 * m
        var f2 = out + 4 * m
        var t1 = tw
        var t2 = tw
        for _ in 0..<m {
            let s1r = f1[0] * t1[0] - f1[1] * t1[1]
            let s1i = f1[0] * t1[1] + f1[1] * t1[0]
            let s2r = f2[0] * t2[0] - f2[1] * t2[1]
            let s2i = f2[0] * t2[1] + f2[1] * t2[0]
            let s3r = s1r + s2r
            let s3i = s1i + s2i
            let s0r = (s1r - s2r) * epi3i
            let s0i = (s1i - s2i) * epi3i
            let mr = f0[0] - 0.5 * s3r
            let mi = f0[1] - 0.5 * s3i
            f0[0] += s3r
            f0[1] += s3i
            f2[0] = mr + s0i
            f2[1] = mi - s0r
            f1[0] = mr - s0i
            f1[1] = mi + s0r
            f0 += 2
            f1 += 2
            f2 += 2
            t1 += 2 * fstride
            t2 += 4 * fstride
        }
    }

    @inline(__always)
    private func butterfly5(_ out: UnsafeMutablePointer<Double>, _ fstride: Int, _ m: Int, _ tw: UnsafePointer<Double>) {
        let yar = tw[2 * fstride * m]
        let yai = tw[2 * fstride * m + 1]
        let ybr = tw[4 * fstride * m]
        let ybi = tw[4 * fstride * m + 1]
        var f0 = out
        var f1 = out + 2 * m
        var f2 = out + 4 * m
        var f3 = out + 6 * m
        var f4 = out + 8 * m
        for u in 0..<m {
            let w1 = tw + 2 * u * fstride
            let w2 = tw + 4 * u * fstride
            let w3 = tw + 6 * u * fstride
            let w4 = tw + 8 * u * fstride
            let s0r = f0[0]
            let s0i = f0[1]
            let s1r = f1[0] * w1[0] - f1[1] * w1[1]
            let s1i = f1[0] * w1[1] + f1[1] * w1[0]
            let s2r = f2[0] * w2[0] - f2[1] * w2[1]
            let s2i = f2[0] * w2[1] + f2[1] * w2[0]
            let s3r = f3[0] * w3[0] - f3[1] * w3[1]
            let s3i = f3[0] * w3[1] + f3[1] * w3[0]
            let s4r = f4[0] * w4[0] - f4[1] * w4[1]
            let s4i = f4[0] * w4[1] + f4[1] * w4[0]
            let s7r = s1r + s4r
            let s7i = s1i + s4i
            let s10r = s1r - s4r
            let s10i = s1i - s4i
            let s8r = s2r + s3r
            let s8i = s2i + s3i
            let s9r = s2r - s3r
            let s9i = s2i - s3i
            f0[0] = s0r + (s7r + s8r)
            f0[1] = s0i + (s7i + s8i)
            let s5r = s0r + s7r * yar + s8r * ybr
            let s5i = s0i + s7i * yar + s8i * ybr
            let s6r = s10i * yai + s9i * ybi
            let s6i = -(s10r * yai) - s9r * ybi
            f1[0] = s5r - s6r
            f1[1] = s5i - s6i
            f4[0] = s5r + s6r
            f4[1] = s5i + s6i
            let s11r = s0r + s7r * ybr + s8r * yar
            let s11i = s0i + s7i * ybr + s8i * yar
            let s12r = -(s10i * ybi) + s9i * yai
            let s12i = s10r * ybi - s9r * yai
            f2[0] = s11r + s12r
            f2[1] = s11i + s12i
            f3[0] = s11r - s12r
            f3[1] = s11i - s12i
            f0 += 2
            f1 += 2
            f2 += 2
            f3 += 2
            f4 += 2
        }
    }

    private func butterflyGeneric(
        _ out: UnsafeMutablePointer<Double>, _ fstride: Int, _ m: Int, _ p: Int, _ tw: UnsafePointer<Double>,
        _ scratch: UnsafeMutablePointer<Double>
    ) {
        let total = n
        for u in 0..<m {
            var k = u
            for q in 0..<p {
                scratch[2 * q] = out[2 * k]
                scratch[2 * q + 1] = out[2 * k + 1]
                k += m
            }
            k = u
            for _ in 0..<p {
                var idx = 0
                var accR = scratch[0]
                var accI = scratch[1]
                for q in 1..<p {
                    idx += fstride * k
                    if idx >= total { idx -= total }
                    let wr = tw[2 * idx]
                    let wi = tw[2 * idx + 1]
                    let xr = scratch[2 * q]
                    let xi = scratch[2 * q + 1]
                    accR += xr * wr - xi * wi
                    accI += xr * wi + xi * wr
                }
                out[2 * k] = accR
                out[2 * k + 1] = accI
                k += m
            }
        }
    }
}

/// Fourier transforms with the conventions of `numpy.fft`.
public enum FFT {
    private static let lock = NSLock()
    private static var plans: [Int: FFTPlan] = [:]

    /// A shared plan for length `n`. Plans are immutable and safe to use from any thread.
    public static func plan(_ n: Int) -> FFTPlan {
        lock.lock()
        defer { lock.unlock() }
        if let p = plans[n] { return p }
        let p = FFTPlan(n)
        if plans.count >= 32 { plans.removeAll() }
        plans[n] = p
        return p
    }

    /// `numpy.fft.fft` of a complex signal given as separate real and imaginary parts.
    public static func fft(re: [Double], im: [Double]) -> (re: [Double], im: [Double]) {
        precondition(re.count == im.count, "fft part size mismatch")
        let n = re.count
        if n == 0 { return ([], []) }
        var input = [Double](repeating: 0, count: 2 * n)
        for i in 0..<n {
            input[2 * i] = re[i]
            input[2 * i + 1] = im[i]
        }
        var output = [Double](repeating: 0, count: 2 * n)
        let p = plan(n)
        let ws = p.makeWorkspace()
        input.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                p.forward(src.baseAddress!, dst.baseAddress!, ws)
            }
        }
        var outRe = [Double](repeating: 0, count: n)
        var outIm = [Double](repeating: 0, count: n)
        for i in 0..<n {
            outRe[i] = output[2 * i]
            outIm[i] = output[2 * i + 1]
        }
        return (outRe, outIm)
    }

    /// `numpy.fft.rfft`: bins 0...n/2 of the transform of a real signal.
    public static func rfft(_ x: [Double]) -> (re: [Double], im: [Double]) {
        let full = fft(re: x, im: [Double](repeating: 0, count: x.count))
        let keep = x.isEmpty ? 0 : x.count / 2 + 1
        return (Array(full.re[0..<keep]), Array(full.im[0..<keep]))
    }

    /// Columns 0...width/2 of `numpy.fft.fft2` of a real plane, interleaved (re, im),
    /// `height` rows of `width/2 + 1` bins. The other columns follow from
    /// F[k][l] = conj(F[(height - k) % height][width - l]).
    static func halfSpectrum2D(_ x: [Double], width: Int, height: Int) -> [Double] {
        precondition(x.count == width * height && width >= 1 && height >= 1, "plane size mismatch")
        let half = width / 2 + 1
        var out = [Double](repeating: 0, count: 2 * half * height)
        let rowPlan = plan(width)
        let rowWS = rowPlan.makeWorkspace()
        var rowIn = [Double](repeating: 0, count: 2 * width)
        var rowOut = [Double](repeating: 0, count: 2 * width)
        x.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                rowIn.withUnsafeMutableBufferPointer { rin in
                    rowOut.withUnsafeMutableBufferPointer { rout in
                        for y in 0..<height {
                            let row = src.baseAddress! + y * width
                            for i in 0..<width { rin[2 * i] = row[i] }
                            rowPlan.forward(rin.baseAddress!, rout.baseAddress!, rowWS)
                            let d = dst.baseAddress! + 2 * half * y
                            for i in 0..<2 * half { d[i] = rout[i] }
                        }
                    }
                }
            }
        }
        if height == 1 { return out }
        let colPlan = plan(height)
        let colWS = colPlan.makeWorkspace()
        var colIn = [Double](repeating: 0, count: 2 * height)
        var colOut = [Double](repeating: 0, count: 2 * height)
        out.withUnsafeMutableBufferPointer { dst in
            colIn.withUnsafeMutableBufferPointer { cin in
                colOut.withUnsafeMutableBufferPointer { cout in
                    let base = dst.baseAddress!
                    for l in 0..<half {
                        var p = base + 2 * l
                        for y in 0..<height {
                            cin[2 * y] = p[0]
                            cin[2 * y + 1] = p[1]
                            p += 2 * half
                        }
                        colPlan.forward(cin.baseAddress!, cout.baseAddress!, colWS)
                        p = base + 2 * l
                        for y in 0..<height {
                            p[0] = cout[2 * y]
                            p[1] = cout[2 * y + 1]
                            p += 2 * half
                        }
                    }
                }
            }
        }
        return out
    }

    /// `numpy.fft.fft2` of a real plane, row-major.
    public static func fft2(_ x: [Double], width: Int, height: Int) -> (re: [Double], im: [Double]) {
        let half = width / 2 + 1
        let spec = halfSpectrum2D(x, width: width, height: height)
        var re = [Double](repeating: 0, count: width * height)
        var im = [Double](repeating: 0, count: width * height)
        for k in 0..<height {
            let mirror = (height - k) % height
            for l in 0..<width {
                if l < half {
                    re[k * width + l] = spec[2 * (k * half + l)]
                    im[k * width + l] = spec[2 * (k * half + l) + 1]
                } else {
                    re[k * width + l] = spec[2 * (mirror * half + (width - l))]
                    im[k * width + l] = -spec[2 * (mirror * half + (width - l)) + 1]
                }
            }
        }
        return (re, im)
    }

    /// `numpy.abs(numpy.fft.fftshift(numpy.fft.fft2(x)))` of a real plane, row-major.
    public static func shiftedMagnitude2D(_ x: [Double], width: Int, height: Int) -> [Double] {
        let half = width / 2 + 1
        let spec = halfSpectrum2D(x, width: width, height: height)
        var mag = [Double](repeating: 0, count: half * height)
        spec.withUnsafeBufferPointer { s in
            mag.withUnsafeMutableBufferPointer { m in
                for i in 0..<half * height {
                    let re = s[2 * i]
                    let im = s[2 * i + 1]
                    m[i] = (re * re + im * im).squareRoot()
                }
            }
        }
        var out = [Double](repeating: 0, count: width * height)
        let sy = height / 2
        let sx = width / 2
        mag.withUnsafeBufferPointer { m in
            out.withUnsafeMutableBufferPointer { o in
                for i in 0..<height {
                    // fftshift: output index i holds input index (i - n/2) mod n.
                    let k = (i - sy + height) % height
                    let mirror = (height - k) % height
                    let dst = o.baseAddress! + i * width
                    for j in 0..<width {
                        let l = (j - sx + width) % width
                        dst[j] = l < half ? m[k * half + l] : m[mirror * half + (width - l)]
                    }
                }
            }
        }
        return out
    }
}
