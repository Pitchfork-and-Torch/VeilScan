import Foundation

/// Image primitives with the arithmetic of the OpenCV 5.1 routines the Python engine calls.
///
/// Rounding and operation order decide results that sit on thresholds, so each routine
/// follows the reference evaluation order. Fused multiply-adds appear exactly where the
/// reference build has them.
public enum CVCompat {
    public enum Border: Sendable {
        /// `BORDER_REFLECT_101`: gfedcb|abcdefgh|gfedcba. The OpenCV default.
        case reflect101
        /// `BORDER_REFLECT`: fedcba|abcdefgh|hgfedcb.
        case reflect
        /// `BORDER_REPLICATE`: aaaaaa|abcdefgh|hhhhhhh.
        case replicate
    }

    /// `cv2.borderInterpolate`: the source index that stands in for `p` outside 0..<count.
    @inlinable
    public static func borderInterpolate(_ p: Int, _ count: Int, _ border: Border) -> Int {
        if p >= 0 && p < count { return p }
        switch border {
        case .replicate:
            return p < 0 ? 0 : count - 1
        case .reflect, .reflect101:
            if count == 1 { return 0 }
            let delta = border == .reflect101 ? 1 : 0
            var q = p
            repeat {
                if q < 0 {
                    q = -q - 1 + delta
                } else {
                    q = count - 1 - (q - count) - delta
                }
            } while q < 0 || q >= count
            return q
        }
    }

    // MARK: Gaussian kernel

    private static func bits(_ raw: UInt64) -> Double { Double(bitPattern: raw) }

    private static let expTable: [UInt64] = [
        0x3ff0000000000000, 0x3ff02c9a3e778061, 0x3ff059b0d3158574, 0x3ff0874518759bc8,
        0x3ff0b5586cf9890f, 0x3ff0e3ec32d3d1a2, 0x3ff11301d0125b51, 0x3ff1429aaea92de0,
        0x3ff172b83c7d517b, 0x3ff1a35beb6fcb75, 0x3ff1d4873168b9aa, 0x3ff2063b88628cd6,
        0x3ff2387a6e756238, 0x3ff26b4565e27cdd, 0x3ff29e9df51fdee1, 0x3ff2d285a6e4030b,
        0x3ff306fe0a31b715, 0x3ff33c08b26416ff, 0x3ff371a7373aa9cb, 0x3ff3a7db34e59ff7,
        0x3ff3dea64c123422, 0x3ff4160a21f72e2a, 0x3ff44e086061892d, 0x3ff486a2b5c13cd0,
        0x3ff4bfdad5362a27, 0x3ff4f9b2769d2ca7, 0x3ff5342b569d4f82, 0x3ff56f4736b527da,
        0x3ff5ab07dd485429, 0x3ff5e76f15ad2148, 0x3ff6247eb03a5585, 0x3ff6623882552225,
        0x3ff6a09e667f3bcd, 0x3ff6dfb23c651a2f, 0x3ff71f75e8ec5f74, 0x3ff75feb564267c9,
        0x3ff7a11473eb0187, 0x3ff7e2f336cf4e62, 0x3ff82589994cce13, 0x3ff868d99b4492ed,
        0x3ff8ace5422aa0db, 0x3ff8f1ae99157736, 0x3ff93737b0cdc5e5, 0x3ff97d829fde4e50,
        0x3ff9c49182a3f090, 0x3ffa0c667b5de565, 0x3ffa5503b23e255d, 0x3ffa9e6b5579fdbf,
        0x3ffae89f995ad3ad, 0x3ffb33a2b84f15fb, 0x3ffb7f76f2fb5e47, 0x3ffbcc1e904bc1d2,
        0x3ffc199bdd85529c, 0x3ffc67f12e57d14b, 0x3ffcb720dcef9069, 0x3ffd072d4a07897c,
        0x3ffd5818dcfba487, 0x3ffda9e603db3285, 0x3ffdfc97337b9b5f, 0x3ffe502ee78b3ff6,
        0x3ffea4afa2a490da, 0x3ffefa1bee615a27, 0x3fff50765b6e4540, 0x3fffa7c1819e90d8,
    ]

    /// The table-driven exp OpenCV uses to build kernels; it differs from libm in the last bits.
    static func softExp(_ x: Double) -> Double {
        let a0p = bits(0x3f83_ce0f_3e46_f431)
        let a5 = 1.0 / a0p
        let a4 = bits(0x3fe6_2e42_fefa_39f1) / a0p
        let a3 = bits(0x3fce_bfbd_ff82_a45a) / a0p
        let a2 = bits(0x3fac_6b08_d81f_ec75) / a0p
        let a1 = bits(0x3f83_b2a7_2b4f_3cd3) / a0p
        let a0 = bits(0x3f55_e7aa_1566_c2a4) / a0p
        let prescale = bits(0x3ff7_1547_652b_82fe) * 64.0
        let postscale = 1.0 / 64.0

        if x.isNaN { return x }
        if x.isInfinite { return x < 0 ? 0.0 : x }
        var x0: Double
        if x.exponent > 10 {
            x0 = x < 0 ? -3000.0 * 64.0 : 3000.0 * 64.0
        } else {
            x0 = x * prescale
        }
        let rounded = x0.rounded(.toNearestOrEven)
        let val0 = Int(rounded)
        var t = (val0 >> 6) + 1023
        t = t < 0 ? 0 : (t > 2047 ? 2047 : t)
        let scale = Double(bitPattern: UInt64(t) << 52)
        x0 = (x0 - rounded) * postscale
        let poly = ((((a0 * x0 + a1) * x0 + a2) * x0 + a3) * x0 + a4) * x0 + a5
        return scale * a0p * bits(expTable[val0 & 63]) * poly
    }

    /// `cv2.getGaussianKernel(n, sigma, cv2.CV_64F)`.
    public static func getGaussianKernel(_ n: Int, sigma: Double = 0) -> [Double] {
        precondition(n > 0, "kernel size must be positive")
        if sigma <= 0 {
            switch n {
            case 1: return [1.0]
            case 3: return [0.25, 0.5, 0.25]
            case 5: return [0.0625, 0.25, 0.375, 0.25, 0.0625]
            case 7: return [0.03125, 0.109375, 0.21875, 0.28125, 0.21875, 0.109375, 0.03125]
            case 9:
                return [4, 13, 30, 51, 60, 51, 30, 13, 4].map { Double($0) / 256.0 }
            default: break
            }
        }
        let sigmaX = sigma > 0 ? sigma : (0.35).addingProduct(Double(n), 0.15)
        let scale2X = -0.125 / (sigmaX * sigmaX)
        let half = (n - 1) / 2
        var values = [Double](repeating: 0, count: half)
        var total = 0.0
        var x = 1 - n
        for i in 0..<half {
            let t = softExp(Double(x * x) * scale2X)
            values[i] = t
            total += t
            x += 2
        }
        total *= 2.0
        total += 1.0
        if n % 2 == 0 { total += 1.0 }
        let norm = 1.0 / total
        var out = [Double](repeating: 0, count: n)
        for i in 0..<half {
            let t = values[i] * norm
            out[i] = t
            out[n - 1 - i] = t
        }
        out[half] = 1.0 * norm
        if n % 2 == 0 { out[half + 1] = out[half] }
        return out
    }

    // MARK: Filters

    /// `cv2.GaussianBlur(src, (ksize, ksize), sigma)` on float64 with the default border.
    ///
    /// `ksize` must be odd. Bit-identical to the reference.
    public static func gaussianBlur(_ src: Plane, ksize: Int, sigma: Double = 0) -> Plane {
        precondition(ksize > 0 && ksize % 2 == 1, "kernel size must be odd")
        let w = src.width
        let h = src.height
        if w == 0 || h == 0 { return src }
        // A one-pixel-wide axis is not filtered.
        let kw = w == 1 ? 1 : ksize
        let kh = h == 1 ? 1 : ksize
        if kw == 1 && kh == 1 { return src }
        let kx = getGaussianKernel(kw, sigma: sigma)
        let ky = getGaussianKernel(kh, sigma: sigma)

        let rx = kw / 2
        var xIndex = [Int](repeating: 0, count: w + 2 * rx)
        for i in 0..<xIndex.count { xIndex[i] = borderInterpolate(i - rx, w, .reflect101) }
        // The row filter fuses multiply and add in its unrolled body, not in the remainder.
        let fused = w - w % 4
        var tmp = [Double](repeating: 0, count: w * h)
        src.data.withUnsafeBufferPointer { s in
            tmp.withUnsafeMutableBufferPointer { t in
                xIndex.withUnsafeBufferPointer { xi in
                    kx.withUnsafeBufferPointer { k in
                        for y in 0..<h {
                            let row = y * w
                            for x in 0..<fused {
                                var acc = k[0] * s[row + xi[x]]
                                for d in 1..<kw {
                                    acc = acc.addingProduct(k[d], s[row + xi[x + d]])
                                }
                                t[row + x] = acc
                            }
                            for x in fused..<w {
                                var acc = k[0] * s[row + xi[x]]
                                for d in 1..<kw {
                                    acc += k[d] * s[row + xi[x + d]]
                                }
                                t[row + x] = acc
                            }
                        }
                    }
                }
            }
        }

        let ry = kh / 2
        var yIndex = [Int](repeating: 0, count: h + 2 * ry)
        for i in 0..<yIndex.count { yIndex[i] = borderInterpolate(i - ry, h, .reflect101) }
        var out = [Double](repeating: 0, count: w * h)
        tmp.withUnsafeBufferPointer { t in
            out.withUnsafeMutableBufferPointer { o in
                for y in 0..<h {
                    let center = yIndex[y + ry] * w
                    let kc = ky[ry]
                    for x in 0..<w { o[y * w + x] = kc * t[center + x] + 0.0 }
                    if ry > 0 {
                        for d in 1...ry {
                            let below = yIndex[y + ry + d] * w
                            let above = yIndex[y + ry - d] * w
                            let kd = ky[ry + d]
                            for x in 0..<w {
                                o[y * w + x] += kd * (t[below + x] + t[above + x])
                            }
                        }
                    }
                }
            }
        }
        return Plane(width: w, height: h, data: out)
    }

    /// `cv2.filter2D(src, -1, kernel, borderType=border)` on float64: correlation with the
    /// anchor at the kernel center.
    ///
    /// Bit-identical to the reference for kernels of fewer than 50 taps; larger kernels go
    /// through a transform there and agree only to rounding.
    public static func filter2D(
        _ src: Plane, kernel: [Double], kernelWidth: Int, kernelHeight: Int, border: Border = .reflect101
    ) -> Plane {
        precondition(kernel.count == kernelWidth * kernelHeight, "kernel size mismatch")
        let w = src.width
        let h = src.height
        if w == 0 || h == 0 { return src }
        let ax = kernelWidth / 2
        let ay = kernelHeight / 2
        var xIndex = [Int](repeating: 0, count: w + kernelWidth - 1)
        for i in 0..<xIndex.count { xIndex[i] = borderInterpolate(i - ax, w, border) }
        var yIndex = [Int](repeating: 0, count: h + kernelHeight - 1)
        for i in 0..<yIndex.count { yIndex[i] = borderInterpolate(i - ay, h, border) }
        var taps: [(dy: Int, dx: Int, k: Double)] = []
        for ky in 0..<kernelHeight {
            for kx in 0..<kernelWidth where kernel[ky * kernelWidth + kx] != 0 {
                taps.append((ky, kx, kernel[ky * kernelWidth + kx]))
            }
        }
        var out = [Double](repeating: 0, count: w * h)
        src.data.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                for tap in taps {
                    let k = tap.k
                    for y in 0..<h {
                        let row = yIndex[y + tap.dy] * w
                        let base = y * w
                        for x in 0..<w {
                            o[base + x] += k * s[row + xIndex[x + tap.dx]]
                        }
                    }
                }
            }
        }
        return Plane(width: w, height: h, data: out)
    }

    // MARK: Color

    private static let hsvTables: (sdiv: [Int32], hdiv: [Int32]) = {
        var sdiv = [Int32](repeating: 0, count: 256)
        var hdiv = [Int32](repeating: 0, count: 256)
        for i in 1..<256 {
            sdiv[i] = Int32((Double(255 << 12) / Double(i)).rounded(.toNearestOrEven))
            hdiv[i] = Int32((Double(180 << 12) / (6.0 * Double(i))).rounded(.toNearestOrEven))
        }
        return (sdiv, hdiv)
    }()

    /// `cv2.cvtColor(rgb, cv2.COLOR_RGB2HSV)` on 8-bit RGB: H in 0..<180, S and V in 0...255.
    public static func rgbToHSV8(_ rgb: Raster) -> Raster {
        precondition(rgb.channels >= 3, "need RGB")
        let n = rgb.width * rgb.height
        let c = rgb.channels
        var out = [UInt8](repeating: 0, count: n * 3)
        let tables = hsvTables
        rgb.pixels.withUnsafeBufferPointer { p in
            out.withUnsafeMutableBufferPointer { o in
                tables.sdiv.withUnsafeBufferPointer { sdiv in
                    tables.hdiv.withUnsafeBufferPointer { hdiv in
                        for i in 0..<n {
                            let r = Int32(p[i * c])
                            let g = Int32(p[i * c + 1])
                            let b = Int32(p[i * c + 2])
                            let v = Swift.max(r, Swift.max(g, b))
                            let vmin = Swift.min(r, Swift.min(g, b))
                            let diff = v - vmin
                            let s = (diff * sdiv[Int(v)] + (1 << 11)) >> 12
                            var hue: Int32
                            if v == r {
                                hue = g - b
                            } else if v == g {
                                hue = b - r + 2 * diff
                            } else {
                                hue = r - g + 4 * diff
                            }
                            hue = (hue * hdiv[Int(diff)] + (1 << 11)) >> 12
                            if hue < 0 { hue += 180 }
                            o[i * 3] = UInt8(truncatingIfNeeded: hue)
                            o[i * 3 + 1] = UInt8(truncatingIfNeeded: s)
                            o[i * 3 + 2] = UInt8(truncatingIfNeeded: v)
                        }
                    }
                }
            }
        }
        return Raster(width: rgb.width, height: rgb.height, channels: 3, pixels: out)
    }

    // MARK: Area resize

    private struct AreaTap {
        var source: Int
        var target: Int
        var weight: Float
    }

    /// How one axis is resampled under INTER_AREA.
    private struct AreaAxis {
        var inverseScale: Double
        var scale: Double
        var integerScale: Int
        var isInteger: Bool

        init(source: Int, target: Int) {
            inverseScale = Double(target) / Double(source)
            scale = 1.0 / inverseScale
            let rounded = scale.rounded(.toNearestOrEven)
            integerScale = abs(rounded) < 2e9 ? Int(rounded) : 0
            isInteger = abs(scale - Double(integerScale)) < Double.ulpOfOne
        }
    }

    /// Source cells and coverage weights for each target cell when shrinking.
    /// The weights are single precision, as in the reference table.
    private static func areaTaps(source: Int, target: Int, scale: Double) -> [AreaTap] {
        var taps = [AreaTap]()
        taps.reserveCapacity(source * 2)
        for d in 0..<target {
            let start = Double(d) * scale
            let end = start + scale
            let cell = Swift.min(scale, Double(source) - start)
            var s1 = Int(start.rounded(.up))
            var s2 = Int(end.rounded(.down))
            s2 = Swift.min(s2, source - 1)
            s1 = Swift.min(s1, s2)
            if Double(s1) - start > 1e-3 {
                taps.append(AreaTap(source: s1 - 1, target: d, weight: Float((Double(s1) - start) / cell)))
            }
            if s1 < s2 {
                for s in s1..<s2 {
                    taps.append(AreaTap(source: s, target: d, weight: Float(1.0 / cell)))
                }
            }
            if end - Double(s2) > 1e-3 {
                let part = Swift.min(Swift.min(end - Double(s2), 1.0), cell)
                taps.append(AreaTap(source: s2, target: d, weight: Float(part / cell)))
            }
        }
        return taps
    }

    /// Left source index and right-hand weight per target index for the bilinear
    /// fallback that INTER_AREA uses when an axis grows. `limit` is the first target
    /// index whose right neighbor would fall outside the source.
    private static func areaLinearTaps(
        source: Int, target: Int, clampEnd: Bool
    ) -> (index: [Int], fraction: [Float], limit: Int) {
        let inverse = Double(target) / Double(source)
        let scale = 1.0 / inverse
        var index = [Int](repeating: 0, count: target)
        var fraction = [Float](repeating: 0, count: target)
        var limit = target
        for d in 0..<target {
            var s = Int((Double(d) * scale).rounded(.down))
            var f = Float(Double(d + 1) - Double(s + 1) * inverse)
            f = f <= 0 ? 0 : f - f.rounded(.down)
            if clampEnd && s + 1 >= source {
                limit = Swift.min(limit, d)
                if s >= source - 1 {
                    f = 0
                    s = source - 1
                }
            }
            index[d] = s
            fraction[d] = f
        }
        return (index, fraction, limit)
    }

    /// `cv2.resize(src, (width, height), interpolation=cv2.INTER_AREA)` on a float64 plane.
    ///
    /// Shrinking on both axes averages the covered area (exactly for integer factors,
    /// with single-precision coverage weights otherwise). If either axis grows, the
    /// reference switches to bilinear interpolation on area-aligned coordinates, and so
    /// does this.
    public static func resizeArea(_ src: Plane, width: Int, height: Int) -> Plane {
        precondition(width > 0 && height > 0 && src.width > 0 && src.height > 0, "empty resize")
        let sw = src.width
        let sh = src.height
        let ax = AreaAxis(source: sw, target: width)
        let ay = AreaAxis(source: sh, target: height)
        var out = [Double](repeating: 0, count: width * height)

        if ax.scale >= 1 && ay.scale >= 1 {
            if ax.isInteger && ay.isInteger {
                let kx = ax.integerScale
                let ky = ay.integerScale
                let area = kx * ky
                let norm = Double(Float(1.0) / Float(area))
                var offsets = [Int](repeating: 0, count: area)
                for y in 0..<ky {
                    for x in 0..<kx { offsets[y * kx + x] = y * sw + x }
                }
                src.data.withUnsafeBufferPointer { s in
                    for dy in 0..<height {
                        for dx in 0..<width {
                            let base = dy * ky * sw + dx * kx
                            var sum = 0.0
                            var k = 0
                            // Summed four at a time, as the reference loop is unrolled.
                            while k <= area - 4 {
                                sum += s[base + offsets[k]] + s[base + offsets[k + 1]]
                                    + s[base + offsets[k + 2]] + s[base + offsets[k + 3]]
                                k += 4
                            }
                            while k < area {
                                sum += s[base + offsets[k]]
                                k += 1
                            }
                            out[dy * width + dx] = sum * norm
                        }
                    }
                }
                return Plane(width: width, height: height, data: out)
            }
            let xtaps = areaTaps(source: sw, target: width, scale: ax.scale)
            let ytaps = areaTaps(source: sh, target: height, scale: ay.scale)
            var buf = [Double](repeating: 0, count: width)
            var sum = [Double](repeating: 0, count: width)
            var previous = ytaps.first?.target ?? 0
            src.data.withUnsafeBufferPointer { s in
                for tap in ytaps {
                    let beta = Double(tap.weight)
                    let row = tap.source * sw
                    for x in 0..<width { buf[x] = 0 }
                    for t in xtaps {
                        buf[t.target] += s[row + t.source] * Double(t.weight)
                    }
                    if tap.target != previous {
                        for x in 0..<width { out[previous * width + x] = sum[x] }
                        for x in 0..<width { sum[x] = beta * buf[x] }
                        previous = tap.target
                    } else {
                        for x in 0..<width { sum[x] += beta * buf[x] }
                    }
                }
            }
            for x in 0..<width { out[previous * width + x] = sum[x] }
            return Plane(width: width, height: height, data: out)
        }

        let xt = areaLinearTaps(source: sw, target: width, clampEnd: true)
        let yt = areaLinearTaps(source: sh, target: height, clampEnd: false)
        var rows = [Double](repeating: 0, count: sh * width)
        src.data.withUnsafeBufferPointer { s in
            for y in 0..<sh {
                for x in 0..<width {
                    let sx = xt.index[x]
                    if x < xt.limit {
                        let f = xt.fraction[x]
                        rows[y * width + x] = s[y * sw + sx] * Double(1 - f) + s[y * sw + sx + 1] * Double(f)
                    } else {
                        rows[y * width + x] = s[y * sw + sx]
                    }
                }
            }
        }
        for dy in 0..<height {
            let r0 = Swift.min(yt.index[dy], sh - 1)
            let r1 = Swift.min(yt.index[dy] + 1, sh - 1)
            let b0 = Double(1 - yt.fraction[dy])
            let b1 = Double(yt.fraction[dy])
            for x in 0..<width {
                out[dy * width + x] = rows[r0 * width + x] * b0 + rows[r1 * width + x] * b1
            }
        }
        return Plane(width: width, height: height, data: out)
    }

    @inline(__always)
    private static func roundToUInt8(_ v: Float) -> UInt8 {
        let r = v.rounded(.toNearestOrEven)
        return r <= 0 ? 0 : (r >= 255 ? 255 : UInt8(r))
    }

    @inline(__always)
    private static func roundToInt16(_ v: Float) -> Int {
        let r = v.rounded(.toNearestOrEven)
        return r <= -32768 ? -32768 : (r >= 32767 ? 32767 : Int(r))
    }

    /// `cv2.resize(src, (width, height), interpolation=cv2.INTER_AREA)` on 8-bit pixels
    /// with any channel count. Bit-identical to the reference.
    ///
    /// Shrinking on both axes averages the covered area. If either axis grows, the
    /// reference switches to fixed-point bilinear interpolation on area-aligned
    /// coordinates, and so does this.
    public static func resizeArea(_ src: Raster, width: Int, height: Int) -> Raster {
        precondition(width > 0 && height > 0 && src.width > 0 && src.height > 0, "empty resize")
        let sw = src.width
        let sh = src.height
        let cn = src.channels
        let ax = AreaAxis(source: sw, target: width)
        let ay = AreaAxis(source: sh, target: height)
        let rowLength = width * cn
        var out = [UInt8](repeating: 0, count: rowLength * height)

        if ax.scale >= 1 && ay.scale >= 1 {
            if ax.isInteger && ay.isInteger {
                let kx = ax.integerScale
                let ky = ay.integerScale
                let area = kx * ky
                let halving = kx == 2 && ky == 2 && (cn == 1 || cn == 3 || cn == 4)
                let norm = Float(1.0) / Float(area)
                src.pixels.withUnsafeBufferPointer { s in
                    for dy in 0..<height {
                        for dx in 0..<width {
                            for c in 0..<cn {
                                var sum = 0
                                for y in 0..<ky {
                                    let base = ((dy * ky + y) * sw + dx * kx) * cn + c
                                    for x in 0..<kx { sum += Int(s[base + x * cn]) }
                                }
                                let o = (dy * width + dx) * cn + c
                                if halving {
                                    out[o] = UInt8((sum + 2) >> 2)
                                } else {
                                    out[o] = roundToUInt8(Float(sum) * norm)
                                }
                            }
                        }
                    }
                }
                return Raster(width: width, height: height, channels: cn, pixels: out)
            }
            let xtaps = areaTaps(source: sw, target: width, scale: ax.scale)
            let ytaps = areaTaps(source: sh, target: height, scale: ay.scale)
            var buf = [Float](repeating: 0, count: rowLength)
            var sum = [Float](repeating: 0, count: rowLength)
            var previous = ytaps.first?.target ?? 0
            src.pixels.withUnsafeBufferPointer { s in
                for tap in ytaps {
                    let beta = tap.weight
                    let row = tap.source * sw * cn
                    for x in 0..<rowLength { buf[x] = 0 }
                    for t in xtaps {
                        let si = row + t.source * cn
                        let di = t.target * cn
                        for c in 0..<cn { buf[di + c] += Float(s[si + c]) * t.weight }
                    }
                    if tap.target != previous {
                        for x in 0..<rowLength { out[previous * rowLength + x] = roundToUInt8(sum[x]) }
                        for x in 0..<rowLength { sum[x] = beta * buf[x] }
                        previous = tap.target
                    } else {
                        for x in 0..<rowLength { sum[x] += beta * buf[x] }
                    }
                }
            }
            for x in 0..<rowLength { out[previous * rowLength + x] = roundToUInt8(sum[x]) }
            return Raster(width: width, height: height, channels: cn, pixels: out)
        }

        // Fixed point with 11 fractional bits per axis.
        let one: Float = 2048
        let xt = areaLinearTaps(source: sw, target: width, clampEnd: true)
        let yt = areaLinearTaps(source: sh, target: height, clampEnd: false)
        var rows = [Int32](repeating: 0, count: sh * rowLength)
        src.pixels.withUnsafeBufferPointer { s in
            for x in 0..<width {
                let sx = xt.index[x]
                if x < xt.limit {
                    let a0 = Int32(roundToInt16((1 - xt.fraction[x]) * one))
                    let a1 = Int32(roundToInt16(xt.fraction[x] * one))
                    for y in 0..<sh {
                        let si = (y * sw + sx) * cn
                        let di = y * rowLength + x * cn
                        for c in 0..<cn {
                            rows[di + c] = Int32(s[si + c]) * a0 + Int32(s[si + cn + c]) * a1
                        }
                    }
                } else {
                    for y in 0..<sh {
                        let si = (y * sw + sx) * cn
                        let di = y * rowLength + x * cn
                        for c in 0..<cn { rows[di + c] = Int32(s[si + c]) * 2048 }
                    }
                }
            }
        }
        rows.withUnsafeBufferPointer { r in
            for dy in 0..<height {
                let r0 = Swift.min(yt.index[dy], sh - 1) * rowLength
                let r1 = Swift.min(yt.index[dy] + 1, sh - 1) * rowLength
                let b0 = Int32(roundToInt16((1 - yt.fraction[dy]) * one))
                let b1 = Int32(roundToInt16(yt.fraction[dy] * one))
                for x in 0..<rowLength {
                    let upper: Int32 = (b0 * (r[r0 + x] >> 4)) >> 16
                    let lower: Int32 = (b1 * (r[r1 + x] >> 4)) >> 16
                    let v: Int32 = (upper + lower + 2) >> 2
                    out[dy * rowLength + x] = UInt8(truncatingIfNeeded: v)
                }
            }
        }
        return Raster(width: width, height: height, channels: cn, pixels: out)
    }
}
