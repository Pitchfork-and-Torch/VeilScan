/// Minimal PNG encoder for 8-bit gray and RGB pixels.
///
/// Every row uses filter 0 and the pixel data is one zlib stream holding a single deflate
/// block with the fixed Huffman code. The output decodes to exactly the pixels given; it is
/// not byte-identical to what another encoder writes for the same image.
public enum PNGWriter {
    /// PNG bytes for `pixels`, row by row, `channels` samples per pixel (1 gray, 3 RGB).
    /// Nil when the size is not positive or does not match the pixel count.
    public static func encode(width: Int, height: Int, channels: Int, pixels: [UInt8]) -> [UInt8]? {
        guard width > 0, height > 0, channels == 1 || channels == 3 else { return nil }
        guard width <= 0x7FFF_FFFF, height <= 0x7FFF_FFFF else { return nil }
        let (rowBytes, o1) = width.multipliedReportingOverflow(by: channels)
        let (total, o2) = rowBytes.multipliedReportingOverflow(by: height)
        if o1 || o2 || pixels.count != total { return nil }

        var rows = [UInt8]()
        rows.reserveCapacity(total + height)
        var at = 0
        for _ in 0..<height {
            rows.append(0)
            rows.append(contentsOf: pixels[at..<(at + rowBytes)])
            at += rowBytes
        }

        var out = [UInt8]()
        out.reserveCapacity(rows.count / 2 + 128)
        out.append(contentsOf: PNG.signature)
        var header = [UInt8]()
        appendU32(&header, UInt32(width))
        appendU32(&header, UInt32(height))
        header.append(8)
        header.append(channels == 1 ? 0 : 2)
        header.append(contentsOf: [0, 0, 0])
        appendChunk(&out, "IHDR", header)
        appendChunk(&out, "IDAT", zlibStream(rows))
        appendChunk(&out, "IEND", [])
        return out
    }

    /// A zlib stream (RFC 1950) around one fixed-Huffman deflate block.
    public static func zlibStream(_ data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0x78, 0x01]
        out.reserveCapacity(data.count / 2 + 64)
        deflateFixed(data, into: &out)
        appendU32(&out, Adler32.checksum(data))
        return out
    }

    private static func appendU32(_ out: inout [UInt8], _ v: UInt32) {
        out.append(UInt8(truncatingIfNeeded: v >> 24))
        out.append(UInt8(truncatingIfNeeded: v >> 16))
        out.append(UInt8(truncatingIfNeeded: v >> 8))
        out.append(UInt8(truncatingIfNeeded: v))
    }

    private static func appendChunk(_ out: inout [UInt8], _ type: String, _ payload: [UInt8]) {
        appendU32(&out, UInt32(payload.count))
        var body = Array(type.utf8)
        body.append(contentsOf: payload)
        out.append(contentsOf: body)
        appendU32(&out, CRC32.checksum(body))
    }

    // MARK: - Deflate

    private static let lengthBase: [Int] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
    ]
    private static let lengthExtra: [Int] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ]
    private static let distBase: [Int] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
        8193, 12289, 16385, 24577,
    ]
    private static let distExtra: [Int] = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    ]

    private static func reversed(_ code: Int, _ bits: Int) -> UInt64 {
        var r = 0
        for k in 0..<bits where code & (1 << k) != 0 { r |= 1 << (bits - 1 - k) }
        return UInt64(r)
    }

    /// Fixed code of literal/length symbol `sym`, already bit-reversed for an LSB-first stream.
    private static func fixedCode(_ sym: Int) -> (bits: UInt64, count: Int) {
        if sym < 144 { return (reversed(0x30 + sym, 8), 8) }
        if sym < 256 { return (reversed(0x190 + sym - 144, 9), 9) }
        if sym < 280 { return (reversed(sym - 256, 7), 7) }
        return (reversed(0xC0 + sym - 280, 8), 8)
    }

    private static let windowSize = 32768
    private static let maxMatch = 258
    private static let hashSize = 1 << 15

    private static func deflateFixed(_ data: [UInt8], into out: inout [UInt8]) {
        var literalBits = [UInt64](repeating: 0, count: 286)
        var literalCount = [Int](repeating: 0, count: 286)
        for sym in 0..<286 {
            let code = fixedCode(sym)
            literalBits[sym] = code.bits
            literalCount[sym] = code.count
        }
        // Symbol, extra bit count, and base for every match length.
        var lengthSymbol = [Int](repeating: 0, count: maxMatch + 1)
        for length in 3...maxMatch {
            var k = lengthBase.count - 1
            while lengthBase[k] > length { k -= 1 }
            lengthSymbol[length] = k
        }
        var distCode = [UInt64](repeating: 0, count: 30)
        for k in 0..<30 { distCode[k] = reversed(k, 5) }

        var acc: UInt64 = 0
        var filled = 0
        func put(_ bits: UInt64, _ count: Int, _ out: inout [UInt8], _ acc: inout UInt64, _ filled: inout Int) {
            acc |= bits << UInt64(filled)
            filled += count
            while filled >= 8 {
                out.append(UInt8(truncatingIfNeeded: acc))
                acc >>= 8
                filled -= 8
            }
        }

        // BFINAL = 1, BTYPE = 01.
        put(0b011, 3, &out, &acc, &filled)

        let n = data.count
        var head = [Int](repeating: -1, count: hashSize)
        data.withUnsafeBufferPointer { src in
            @inline(__always) func hash(_ i: Int) -> Int {
                let v = (UInt32(src[i]) << 16) | (UInt32(src[i + 1]) << 8) | UInt32(src[i + 2])
                return Int((v &* 2_654_435_761) >> 17)
            }
            var i = 0
            while i < n {
                var matchLength = 0
                var matchDistance = 0
                if i + 3 <= n {
                    let h = hash(i)
                    let candidate = head[h]
                    head[h] = i
                    if candidate >= 0 && i - candidate <= windowSize {
                        let limit = min(maxMatch, n - i)
                        var length = 0
                        while length < limit && src[candidate + length] == src[i + length] { length += 1 }
                        if length >= 3 {
                            matchLength = length
                            matchDistance = i - candidate
                        }
                    }
                }
                if matchLength == 0 {
                    let sym = Int(src[i])
                    put(literalBits[sym], literalCount[sym], &out, &acc, &filled)
                    i += 1
                    continue
                }
                let k = lengthSymbol[matchLength]
                put(literalBits[257 + k], literalCount[257 + k], &out, &acc, &filled)
                if lengthExtra[k] > 0 {
                    put(UInt64(matchLength - lengthBase[k]), lengthExtra[k], &out, &acc, &filled)
                }
                var d = distBase.count - 1
                while distBase[d] > matchDistance { d -= 1 }
                put(distCode[d], 5, &out, &acc, &filled)
                if distExtra[d] > 0 {
                    put(UInt64(matchDistance - distBase[d]), distExtra[d], &out, &acc, &filled)
                }
                // Index the start of the skipped run so later rows can still find it.
                let end = i + matchLength
                var j = i + 1
                let indexed = min(end, i + 16)
                while j < indexed && j + 3 <= n {
                    head[hash(j)] = j
                    j += 1
                }
                i = end
            }
        }
        // End of block.
        put(literalBits[256], literalCount[256], &out, &acc, &filled)
        if filled > 0 { out.append(UInt8(truncatingIfNeeded: acc)) }
    }
}
