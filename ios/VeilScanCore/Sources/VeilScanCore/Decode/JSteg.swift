// Port of `veilscan.decode.jsteg`: JSteg-style LSB of JPEG quantized DCT AC coefficients.

/// Classic JSteg walks over the luma coefficients of a JPEG.
public enum JSteg {
    /// Zigzag position to natural (row-major) index inside an 8x8 block.
    public static let zigzag: [Int] = [
        0, 1, 8, 16, 9, 2, 3, 10,
        17, 24, 32, 25, 18, 11, 4, 5,
        12, 19, 26, 33, 40, 48, 41, 34,
        27, 20, 13, 6, 7, 14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36,
        29, 22, 15, 23, 30, 37, 44, 51,
        58, 59, 52, 45, 38, 31, 39, 46,
        53, 60, 61, 54, 47, 55, 62, 63,
    ]

    /// LSB of each AC coefficient, blocks in raster order, coefficients in zigzag order.
    ///
    /// `blocks` holds 64 natural-order coefficients per block, `blocksWide` blocks per row.
    /// The block rectangle is `bx0..<bx1` by `by0..<by1`.
    static func acBits(
        _ blocks: [Int16], blocksWide: Int, bx0: Int, by0: Int, bx1: Int, by1: Int, skipZero: Bool
    ) -> [UInt8] {
        if bx1 <= bx0 || by1 <= by0 { return [] }
        var out: [UInt8] = []
        out.reserveCapacity((bx1 - bx0) * (by1 - by0) * 63)
        blocks.withUnsafeBufferPointer { c in
            zigzag.withUnsafeBufferPointer { zz in
                for by in by0..<by1 {
                    for bx in bx0..<bx1 {
                        let base = (by * blocksWide + bx) * 64
                        for k in 1..<64 {
                            let v = c[base + zz[k]]
                            if skipZero && v == 0 { continue }
                            out.append(UInt8(truncatingIfNeeded: v) & 1)
                        }
                    }
                }
            }
        }
        return out
    }

    /// (layout id, packed bytes) for the four walks of one coefficient plane: nonzero or all
    /// AC coefficients, MSB or LSB first. `box` is a pixel rectangle; the walk covers the
    /// blocks it touches. `maxBits` keeps only the start of each stream.
    public static func payloads(
        blocks: [Int16], blocksWide: Int, blocksHigh: Int, box: DecodeBox? = nil, maxBits: Int? = nil
    ) -> [(layout: String, raw: [UInt8])] {
        var bx0 = 0
        var by0 = 0
        var bx1 = blocksWide
        var by1 = blocksHigh
        var tag = "jsteg-Y"
        if let box {
            // An arithmetic shift is floor division by 8, as the reference computes it.
            bx0 = max(0, box.x >> 3)
            by0 = max(0, box.y >> 3)
            bx1 = min(blocksWide, (box.x + box.w + 7) >> 3)
            by1 = min(blocksHigh, (box.y + box.h + 7) >> 3)
            tag = "jsteg-Y-\(box.x),\(box.y)"
        }
        var out: [(layout: String, raw: [UInt8])] = []
        for skipZero in [true, false] {
            var bits = acBits(
                blocks, blocksWide: blocksWide, bx0: bx0, by0: by0, bx1: bx1, by1: by1, skipZero: skipZero)
            if let maxBits, bits.count > maxBits { bits.removeSubrange(max(0, maxBits)...) }
            for msb in [true, false] {
                let raw = LSB.packBits(bits, msbFirst: msb)
                out.append(("\(tag)-\(skipZero ? "nz" : "allac")-zz-\(msb ? "msb" : "lsb")", raw))
            }
        }
        return out
    }
}
