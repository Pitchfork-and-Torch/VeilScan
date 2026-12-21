/// DEFLATE decoder (RFC 1950, 1951, 1952) with an output cap.
///
/// The error rules follow zlib so a damaged or hostile stream is rejected at the same
/// point: over-subscribed and incomplete code sets, a missing end-of-block code, a
/// distance past the start of the output, a bad stored length, and a bad trailer.
public enum Inflate {
    public enum Format: Sendable {
        /// zlib header and Adler-32 trailer. Python `wbits = 15`.
        case zlib
        /// Raw DEFLATE. Python `wbits = -15`.
        case raw
        /// gzip header and CRC-32 trailer. Python `wbits = 31`.
        case gzip
    }

    public struct Result {
        /// Bytes produced before the stream ended, failed, or reached the cap.
        public var output: [UInt8]
        /// True when the stream ended cleanly and its trailer checked out. Python `decompressobj.eof`.
        public var finished: Bool
        /// True when the stream is damaged. Python `zlib.error`.
        public var failed: Bool
        /// True when decoding stopped because the stream holds more than `limit` bytes.
        public var overLimit: Bool
        /// Input bytes used by the stream, header and trailer included. Valid when `finished`.
        public var consumed: Int
    }

    /// Decode one stream that starts at `offset`. The output never grows past `limit` bytes;
    /// nil is unbounded. Like zlib, the decoder stops only when it has a byte to write and no
    /// room for it, so a stream of exactly `limit` bytes still has its trailer checked.
    public static func decode(
        _ data: [UInt8],
        offset: Int = 0,
        format: Format = .zlib,
        limit: Int? = nil
    ) -> Result {
        data.withUnsafeBufferPointer { buf -> Result in
            let start = Swift.min(Swift.max(0, offset), buf.count)
            let slice = UnsafeBufferPointer(rebasing: buf[start...])
            var decoder = Decoder(input: slice, limit: limit)
            decoder.run(format: format)
            return Result(
                output: decoder.out,
                finished: decoder.finished,
                failed: decoder.failed,
                overLimit: decoder.overLimit,
                consumed: decoder.consumed
            )
        }
    }

    /// Python `zlib.decompress(data, wbits)`: the whole output, or nil on a bad or truncated stream.
    public static func decompress(_ data: [UInt8], format: Format = .zlib) -> [UInt8]? {
        let r = decode(data, format: format)
        return r.finished ? r.output : nil
    }
}

/// Port of `veilscan.inflate.inflate_capped`: `(output, hitCap)`.
///
/// Output is nil on a bad or truncated stream. Memory is bounded by `limit`. Bytes after
/// the end of the stream are ignored.
public func inflateCapped(
    _ data: [UInt8],
    limit: Int,
    format: Inflate.Format = .zlib
) -> (output: [UInt8]?, capped: Bool) {
    if limit <= 0 { return (nil, true) }
    let unbounded = limit >= (1 << 60)
    // One byte of slack tells "exactly at the cap" from "over the cap".
    let r = Inflate.decode(data, format: format, limit: unbounded ? nil : limit + 1)
    if r.failed { return (nil, false) }
    if !unbounded && (r.overLimit || r.output.count > limit) { return (nil, true) }
    if !r.finished { return (nil, false) }
    return (r.output, false)
}

private struct HuffmanTable {
    /// Entry: symbol << 4 | code length. Zero marks an unused code.
    var entries: [UInt16]
    var bits: Int
}

private struct Decoder {
    let input: UnsafeBufferPointer<UInt8>
    let limit: Int?
    var out: [UInt8] = []
    var finished = false
    var failed = false
    var overLimit = false
    var consumed = 0

    private var pos = 0
    private var bitBuf: UInt64 = 0
    private var bitCount = 0
    /// Zero bytes fed past the end of the input. Using any of them means the stream is truncated.
    private var padBytes = 0

    init(input: UnsafeBufferPointer<UInt8>, limit: Int?) {
        self.input = input
        self.limit = limit
    }

    private static let lengthBase: [UInt16] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
    ]
    private static let lengthExtra: [UInt8] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ]
    private static let distBase: [UInt16] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097,
        6145, 8193, 12289, 16385, 24577,
    ]
    private static let distExtra: [UInt8] = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    ]
    private static let codeOrder: [Int] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    private static let fixedLiteral: HuffmanTable = {
        var lens = [UInt8](repeating: 8, count: 288)
        for i in 144..<256 { lens[i] = 9 }
        for i in 256..<280 { lens[i] = 7 }
        return Decoder.buildTable(lens, kind: .literal)!
    }()

    private static let fixedDistance: HuffmanTable = {
        Decoder.buildTable([UInt8](repeating: 5, count: 32), kind: .distance)!
    }()

    private enum TableKind { case codeLengths, literal, distance }

    /// zlib `inflate_table`. Nil on an over-subscribed set, or an incomplete set that
    /// zlib does not accept (it allows one only for a single one-bit code).
    private static func buildTable(_ lens: [UInt8], kind: TableKind) -> HuffmanTable? {
        var count = [Int](repeating: 0, count: 16)
        for l in lens { count[Int(l)] += 1 }
        var maxLen = 15
        while maxLen >= 1 && count[maxLen] == 0 { maxLen -= 1 }
        if maxLen == 0 {
            // No codes at all. zlib builds a table of invalid entries; using it is the error.
            return HuffmanTable(entries: [0, 0], bits: 1)
        }
        var left = 1
        for len in 1...15 {
            left <<= 1
            left -= count[len]
            if left < 0 { return nil }
        }
        if left > 0 && (kind == .codeLengths || maxLen != 1) { return nil }

        var nextCode = [Int](repeating: 0, count: 16)
        var code = 0
        for len in 1...15 {
            code = (code + count[len - 1]) << 1
            nextCode[len] = code
        }
        let size = 1 << maxLen
        var entries = [UInt16](repeating: 0, count: size)
        for (sym, l) in lens.enumerated() where l != 0 {
            let len = Int(l)
            let c = nextCode[len]
            nextCode[len] += 1
            var rev = 0
            var tmp = c
            for _ in 0..<len {
                rev = (rev << 1) | (tmp & 1)
                tmp >>= 1
            }
            let entry = UInt16(sym << 4 | len)
            var i = rev
            let step = 1 << len
            while i < size {
                entries[i] = entry
                i += step
            }
        }
        return HuffmanTable(entries: entries, bits: maxLen)
    }

    @inline(__always)
    private mutating func refill() {
        while bitCount <= 56 {
            if pos < input.count {
                bitBuf |= UInt64(input[pos]) << UInt64(bitCount)
                pos += 1
            } else {
                padBytes += 1
            }
            bitCount += 8
        }
    }

    @inline(__always)
    private mutating func bits(_ n: Int) -> Int {
        if n == 0 { return 0 }
        if bitCount < n { refill() }
        let v = Int(bitBuf & ((UInt64(1) << UInt64(n)) - 1))
        bitBuf >>= UInt64(n)
        bitCount -= n
        return v
    }

    /// Real and padded input bits consumed so far.
    private var bitsUsed: Int { (pos + padBytes) * 8 - bitCount }

    /// True when the decoder has read past the end of the real input.
    private var truncated: Bool { bitsUsed > input.count * 8 }

    private mutating func alignToByte() {
        let drop = bitCount & 7
        bitBuf >>= UInt64(drop)
        bitCount -= drop
    }

    @inline(__always)
    private mutating func symbol(_ table: HuffmanTable) -> Int {
        if bitCount < 15 { refill() }
        let e = table.entries[Int(truncatingIfNeeded: bitBuf) & ((1 << table.bits) - 1)]
        let len = Int(e & 15)
        if len == 0 { return -1 }
        bitBuf >>= UInt64(len)
        bitCount -= len
        return Int(e >> 4)
    }

    mutating func run(format: Inflate.Format) {
        switch format {
        case .raw:
            if !inflateBody() { return }
            if truncated { return }
        case .zlib:
            if input.count < 2 { return }
            let cmf = bits(8)
            let flg = bits(8)
            if (cmf << 8 | flg) % 31 != 0 || cmf & 15 != 8 || cmf >> 4 > 7 || flg & 0x20 != 0 {
                failed = true
                return
            }
            if !inflateBody() { return }
            alignToByte()
            var want: UInt32 = 0
            for _ in 0..<4 { want = (want << 8) | UInt32(bits(8)) }
            if truncated { return }
            if want != Adler32.checksum(out) {
                failed = true
                return
            }
        case .gzip:
            if !gzipHeader() { return }
            if !inflateBody() { return }
            alignToByte()
            var crc: UInt32 = 0
            for i in 0..<4 { crc |= UInt32(bits(8)) << UInt32(8 * i) }
            var size: UInt32 = 0
            for i in 0..<4 { size |= UInt32(bits(8)) << UInt32(8 * i) }
            if truncated { return }
            if crc != CRC32.checksum(out) || size != UInt32(truncatingIfNeeded: out.count) {
                failed = true
                return
            }
        }
        consumed = (bitsUsed + 7) / 8
        finished = true
    }

    private mutating func gzipHeader() -> Bool {
        var header = [UInt8]()
        for _ in 0..<10 { header.append(UInt8(bits(8))) }
        if truncated { return false }
        if header[0] != 0x1F || header[1] != 0x8B || header[2] != 8 || header[3] & 0xE0 != 0 {
            failed = true
            return false
        }
        let flags = header[3]
        if flags & 4 != 0 {
            let lo = bits(8)
            let hi = bits(8)
            header.append(UInt8(lo))
            header.append(UInt8(hi))
            for _ in 0..<(lo | hi << 8) {
                header.append(UInt8(bits(8)))
                if truncated { return false }
            }
        }
        for flag: UInt8 in [8, 16] where flags & flag != 0 {
            while true {
                let b = bits(8)
                if truncated { return false }
                header.append(UInt8(b))
                if b == 0 { break }
            }
        }
        if flags & 2 != 0 {
            let want = bits(8) | bits(8) << 8
            if truncated { return false }
            if want != Int(CRC32.checksum(header) & 0xFFFF) {
                failed = true
                return false
            }
        }
        return !truncated
    }

    /// Decode blocks until the final one. False when decoding stopped early.
    private mutating func inflateBody() -> Bool {
        while true {
            let last = bits(1)
            let type = bits(2)
            if truncated { return false }
            switch type {
            case 0:
                if !storedBlock() { return false }
            case 1:
                if !codedBlock(Decoder.fixedLiteral, Decoder.fixedDistance) { return false }
            case 2:
                guard let (lit, dist) = dynamicTables() else { return false }
                if !codedBlock(lit, dist) { return false }
            default:
                failed = true
                return false
            }
            if last == 1 { return true }
        }
    }

    private mutating func storedBlock() -> Bool {
        alignToByte()
        let len = bits(16)
        let nlen = bits(16)
        if truncated { return false }
        if len != (~nlen & 0xFFFF) {
            failed = true
            return false
        }
        var left = len
        while left > 0 {
            let b = bits(8)
            if truncated { return false }
            if let limit, out.count >= limit {
                overLimit = true
                return false
            }
            out.append(UInt8(b))
            left -= 1
        }
        return true
    }

    private mutating func dynamicTables() -> (HuffmanTable, HuffmanTable)? {
        let nlen = bits(5) + 257
        let ndist = bits(5) + 1
        let ncode = bits(4) + 4
        if truncated { return nil }
        if nlen > 286 || ndist > 30 {
            failed = true
            return nil
        }
        var codeLens = [UInt8](repeating: 0, count: 19)
        for i in 0..<ncode { codeLens[Decoder.codeOrder[i]] = UInt8(bits(3)) }
        if truncated { return nil }
        guard let codeTable = Decoder.buildTable(codeLens, kind: .codeLengths) else {
            failed = true
            return nil
        }
        var lens = [UInt8](repeating: 0, count: nlen + ndist)
        var i = 0
        while i < nlen + ndist {
            let sym = symbol(codeTable)
            if truncated { return nil }
            if sym < 0 {
                failed = true
                return nil
            }
            if sym < 16 {
                lens[i] = UInt8(sym)
                i += 1
                continue
            }
            var value: UInt8 = 0
            var rep: Int
            if sym == 16 {
                if i == 0 {
                    failed = true
                    return nil
                }
                value = lens[i - 1]
                rep = 3 + bits(2)
            } else if sym == 17 {
                rep = 3 + bits(3)
            } else {
                rep = 11 + bits(7)
            }
            if truncated { return nil }
            if i + rep > nlen + ndist {
                failed = true
                return nil
            }
            while rep > 0 {
                lens[i] = value
                i += 1
                rep -= 1
            }
        }
        if lens[256] == 0 {
            failed = true
            return nil
        }
        guard let lit = Decoder.buildTable(Array(lens[0..<nlen]), kind: .literal),
              let dist = Decoder.buildTable(Array(lens[nlen...]), kind: .distance)
        else {
            failed = true
            return nil
        }
        return (lit, dist)
    }

    private mutating func codedBlock(_ lit: HuffmanTable, _ dist: HuffmanTable) -> Bool {
        while true {
            let sym = symbol(lit)
            if sym < 0 {
                if truncated { return false }
                failed = true
                return false
            }
            if sym < 256 {
                if truncated { return false }
                if let limit, out.count >= limit {
                    overLimit = true
                    return false
                }
                out.append(UInt8(sym))
                continue
            }
            if sym == 256 {
                return !truncated
            }
            let li = sym - 257
            if li >= 29 {
                if truncated { return false }
                failed = true
                return false
            }
            let length = Int(Decoder.lengthBase[li]) + bits(Int(Decoder.lengthExtra[li]))
            let dsym = symbol(dist)
            if dsym < 0 || dsym >= 30 {
                if truncated { return false }
                failed = true
                return false
            }
            let distance = Int(Decoder.distBase[dsym]) + bits(Int(Decoder.distExtra[dsym]))
            if truncated { return false }
            // zlib checks for room before it checks the distance.
            if let limit, out.count >= limit {
                overLimit = true
                return false
            }
            if distance > out.count {
                failed = true
                return false
            }
            var copy = length
            var short = false
            if let limit, out.count + copy > limit {
                copy = limit - out.count
                short = true
            }
            var from = out.count - distance
            if out.capacity < out.count + copy {
                // An exact reservation per match reallocates on every match of a long run.
                out.reserveCapacity(Swift.max(out.count + copy, out.capacity * 2))
            }
            for _ in 0..<copy {
                out.append(out[from])
                from += 1
            }
            if short {
                overLimit = true
                return false
            }
        }
    }
}
