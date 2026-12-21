// Port of the read side of `veilscan.decode.lsb`: sequential LSB extraction and bit packing.

/// Sequential LSB extraction on raw pixels (no canvas, no JPEG decode).
public enum LSB {
    /// Bit order within a byte, reversed. LSB-first packing is MSB-first packing through this table.
    public static let bitReverse: [UInt8] = (0..<256).map { value -> UInt8 in
        var v = UInt8(value)
        var r: UInt8 = 0
        for _ in 0..<8 {
            r = (r << 1) | (v & 1)
            v >>= 1
        }
        return r
    }

    enum Walk: Equatable {
        case channel(Int)
        case interleaved
        case planar

        init?(_ name: String) {
            switch name {
            case "r": self = .channel(0)
            case "g": self = .channel(1)
            case "b": self = .channel(2)
            case "rgb": self = .interleaved
            case "rgb-planar": self = .planar
            default: return nil
            }
        }
    }

    /// One 0/1 value per walked sample, in walk order. Empty for an unknown walk or an
    /// image with two channels, the cases the reference rejects.
    public static func extractBits(_ image: Raster, layout: LSBLayout) -> [UInt8] {
        guard let walk = Walk(layout.walk), image.channels == 1 || image.channels >= 3 else { return [] }
        let n = image.width * image.height
        let ch = image.channels
        let shift = UInt8(layout.bit)
        // A gray raster reads as three equal channels.
        func offset(_ c: Int) -> Int { ch == 1 ? 0 : c }
        var out: [UInt8]
        switch walk {
        case .channel(let c):
            out = [UInt8](repeating: 0, count: n)
            let o = offset(c)
            image.pixels.withUnsafeBufferPointer { px in
                for i in 0..<n { out[i] = (px[i * ch + o] >> shift) & 1 }
            }
        case .interleaved:
            out = [UInt8](repeating: 0, count: n * 3)
            image.pixels.withUnsafeBufferPointer { px in
                for i in 0..<n {
                    out[i * 3] = (px[i * ch + offset(0)] >> shift) & 1
                    out[i * 3 + 1] = (px[i * ch + offset(1)] >> shift) & 1
                    out[i * 3 + 2] = (px[i * ch + offset(2)] >> shift) & 1
                }
            }
        case .planar:
            out = [UInt8](repeating: 0, count: n * 3)
            image.pixels.withUnsafeBufferPointer { px in
                for c in 0..<3 {
                    let o = offset(c)
                    for i in 0..<n { out[c * n + i] = (px[i * ch + o] >> shift) & 1 }
                }
            }
        }
        return out
    }

    /// `numpy.packbits` on the low bit of each element. A trailing partial byte is dropped.
    public static func packBits(_ bits: [UInt8], msbFirst: Bool) -> [UInt8] {
        let n = bits.count / 8
        if n == 0 { return [] }
        var out = [UInt8](repeating: 0, count: n)
        bits.withUnsafeBufferPointer { b in
            out.withUnsafeMutableBufferPointer { o in
                for i in 0..<n {
                    let k = i * 8
                    var v: UInt8 = 0
                    if msbFirst {
                        for j in 0..<8 { v = (v << 1) | (b[k + j] & 1) }
                    } else {
                        for j in 0..<8 { v |= (b[k + j] & 1) << UInt8(j) }
                    }
                    o[i] = v
                }
            }
        }
        return out
    }

    /// MSB-first packing of one walk over a rectangle of the image, written straight from
    /// the pixels. Same bytes as `packBits(extractBits(crop), msbFirst: true)`.
    static func packRegion(
        _ image: Raster, x0: Int, y0: Int, width: Int, height: Int, walk: Walk, bit: Int, into out: inout [UInt8]
    ) {
        out.removeAll(keepingCapacity: true)
        let ch = image.channels
        guard width > 0, height > 0, ch == 1 || ch >= 3 else { return }
        let samples = width * height
        let total: Int
        switch walk {
        case .channel: total = samples / 8
        case .interleaved, .planar: total = samples * 3 / 8
        }
        if total == 0 { return }
        out.append(contentsOf: repeatElement(0, count: total))
        let shift = UInt8(bit)
        let stride = image.width * ch
        image.pixels.withUnsafeBufferPointer { px in
            out.withUnsafeMutableBufferPointer { o in
                var acc: UInt8 = 0
                var filled = 0
                var at = 0
                @inline(__always) func push(_ v: UInt8) {
                    acc = (acc << 1) | ((v >> shift) & 1)
                    filled += 1
                    if filled == 8 {
                        if at < total { o[at] = acc }
                        at += 1
                        acc = 0
                        filled = 0
                    }
                }
                func plane(_ c: Int) {
                    let co = ch == 1 ? 0 : c
                    for y in y0..<y0 + height {
                        var p = y * stride + x0 * ch + co
                        for _ in 0..<width {
                            push(px[p])
                            p += ch
                        }
                    }
                }
                switch walk {
                case .channel(let c):
                    plane(c)
                case .planar:
                    plane(0)
                    plane(1)
                    plane(2)
                case .interleaved:
                    let g = ch == 1 ? 0 : 1
                    let b = ch == 1 ? 0 : 2
                    for y in y0..<y0 + height {
                        var p = y * stride + x0 * ch
                        for _ in 0..<width {
                            push(px[p])
                            push(px[p + g])
                            push(px[p + b])
                            p += ch
                        }
                    }
                }
            }
        }
    }
}
