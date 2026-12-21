/// PNG structure read: chunk CRCs, rows the header hides, bytes after the pixel data.
/// Port of `veilscan.hunt.png_structure`.
///
/// This is extract, not repair. A rebuilt image is a new copy in memory. The
/// input bytes are never changed.
public enum PNGStructure {
    static let keepTail = 64 * 1024
    static let step = 1 << 20
    /// Rows past the declared height are counted exactly up to this many raw bytes.
    static let extraLimit = 64 * 1024 * 1024
    static let maxWidthSearch = 32768
    static let maxAfter = 8 * 1024 * 1024

    public struct Chunk: Equatable, Sendable {
        /// Four type bytes.
        public var type: [UInt8]
        /// Offset of the length field.
        public var offset: Int
        /// Declared payload length.
        public var length: Int
        public var crcOK: Bool

        /// Type bytes as Latin-1 text.
        public var name: String { type.latin1String() }
    }

    public struct Structure: Sendable {
        public var chunks: [Chunk] = []
        public var width = 0
        public var height = 0
        public var depth = 0
        public var color = 0
        public var interlace = 0
        /// Bytes per row, filter byte included.
        public var stride = 0
        /// Inflated IDAT size, counted up to the limit.
        public var rawBytes = 0
        public var rawCapped = false
        public var corrupt = false
        public var streamEnded = false
        /// Last inflated bytes, for a short surplus.
        public var tail: [UInt8] = []
        /// IDAT bytes after the zlib stream end.
        public var afterZlib: [UInt8] = []
        public var badCRC: [Chunk] = []
        /// (width, height) that matches the stored IHDR CRC.
        public var recovered: (width: Int, height: Int)?

        public var expected: Int {
            let (v, over) = height.multipliedReportingOverflow(by: stride)
            return over ? Int.max : v
        }

        public var rowsPresent: Int { stride != 0 ? rawBytes / stride : 0 }

        /// Inflated bytes after the last declared row, when they are few enough to keep.
        public var surplus: [UInt8] {
            let extra = rawBytes - expected
            if interlace != 0 || rawCapped || extra <= 0 || extra > tail.count { return [] }
            return Array(tail[(tail.count - extra)...])
        }

        public var hiddenRows: Int {
            stride != 0 && interlace == 0 ? max(0, rowsPresent - height) : 0
        }
    }

    public static func rowStride(width: Int, depth: Int, color: Int) -> Int {
        let channels: Int
        switch color {
        case 0, 3: channels = 1
        case 2: channels = 3
        case 4: channels = 2
        case 6: channels = 4
        default: return 0
        }
        guard depth == 1 || depth == 2 || depth == 4 || depth == 8 || depth == 16, width > 0 else { return 0 }
        return 1 + (width * channels * depth + 7) / 8
    }

    public static func ihdrBody(width: Int, height: Int, depth: Int, color: Int, interlace: Int = 0) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(13)
        for v in [width, height] {
            out.append(UInt8((v >> 24) & 0xFF))
            out.append(UInt8((v >> 16) & 0xFF))
            out.append(UInt8((v >> 8) & 0xFF))
            out.append(UInt8(v & 0xFF))
        }
        out.append(UInt8(truncatingIfNeeded: depth))
        out.append(UInt8(truncatingIfNeeded: color))
        out.append(0)
        out.append(0)
        out.append(UInt8(truncatingIfNeeded: interlace))
        return out
    }

    /// Chunk list and CRC check. With `countRows`, the IDAT stream is also inflated and measured.
    public static func readStructure(_ data: [UInt8], countRows: Bool = true) -> Structure? {
        guard data.starts(withBytes: PNG.signature) else { return nil }
        var st = Structure()
        var pos = 8
        let n = data.count
        let counter = RowCounter()
        var ihdrCRC: UInt32?
        let ihdr = Array("IHDR".utf8)
        let idat = Array("IDAT".utf8)
        let iend = Array("IEND".utf8)
        data.withUnsafeBufferPointer { buf in
            while pos + 8 <= n {
                let length = data.u32be(pos)
                let ctype = Array(buf[pos + 4..<pos + 8])
                let end = pos + 12 + length
                if end > n { break }
                let stored = UInt32(truncatingIfNeeded: data.u32be(end - 4))
                let crc = CRC32.checksum(UnsafeBufferPointer(rebasing: buf[pos + 4..<pos + 8 + length]))
                let ok = crc == stored
                let chunk = Chunk(type: ctype, offset: pos, length: length, crcOK: ok)
                st.chunks.append(chunk)
                if !ok { st.badCRC.append(chunk) }
                if ctype == ihdr && length == 13 && st.width == 0 {
                    st.width = data.u32be(pos + 8)
                    st.height = data.u32be(pos + 12)
                    st.depth = Int(buf[pos + 16])
                    st.color = Int(buf[pos + 17])
                    st.interlace = Int(buf[pos + 20])
                    st.stride = rowStride(width: st.width, depth: st.depth, color: st.color)
                    ihdrCRC = stored
                } else if ctype == idat && st.stride != 0 && countRows {
                    if st.streamEnded {
                        // A whole IDAT chunk after the zlib stream already ended.
                        appendAfter(&st, buf, pos + 8, pos + 8 + length)
                    } else if !st.rawCapped && !st.corrupt {
                        counter.feed(&st, buf, pos + 8, pos + 8 + length)
                    }
                }
                pos = end
                if ctype == iend { break }
            }
            if countRows && st.stride != 0 && !st.streamEnded && !st.rawCapped && !st.corrupt && st.rawBytes != 0 {
                counter.feed(&st, buf, 0, 0)
            }
        }
        st.tail = counter.tail()
        if let first = st.badCRC.first, first.type == ihdr, let ihdrCRC, st.stride != 0 {
            st.recovered = recoverSize(st, ihdrCRC)
        }
        return st
    }

    private static func appendAfter(_ st: inout Structure, _ buf: UnsafeBufferPointer<UInt8>, _ from: Int, _ to: Int) {
        let room = maxAfter - st.afterZlib.count
        if room <= 0 || to <= from { return }
        st.afterZlib.append(contentsOf: buf[from..<min(to, from + room)])
    }

    /// Inflates IDAT bodies in bounded steps the way `zlib.decompressobj().decompress(buf, step)`
    /// does. Counts output and keeps only its tail.
    private final class RowCounter {
        private let stream = ZlibStream()
        private var buffer: UnsafeMutablePointer<UInt8>?
        private let capacity = PNGStructure.keepTail + PNGStructure.step
        /// End of the output accepted so far, inside `buffer`.
        private var op = 0
        /// Bytes before `op` that belong to the stream, at most `keepTail`.
        private var kept = 0

        deinit {
            buffer?.deallocate()
        }

        func tail() -> [UInt8] {
            guard let buffer, kept > 0 else { return [] }
            return Array(UnsafeBufferPointer(start: buffer + (op - kept), count: kept))
        }

        func feed(_ st: inout Structure, _ buf: UnsafeBufferPointer<UInt8>, _ from: Int, _ to: Int) {
            guard let src = buf.baseAddress else { return }
            if buffer == nil { buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity) }
            let dst = buffer!
            let (sum, over) = st.expected.addingReportingOverflow(PNGStructure.extraLimit)
            let limit = over ? Int.max : sum
            var pos = from
            var first = true
            while pos < to || first {
                first = false
                if op + PNGStructure.step > capacity {
                    // Slide the kept tail to the front. It is also the window for back references.
                    dst.update(from: dst + (op - kept), count: kept)
                    op = kept
                }
                let start = op
                var end = op
                let status = stream.run(src, &pos, to, dst, &end, start + PNGStructure.step)
                if status == .dataError || status == .needDict {
                    // The failing call returns nothing, so its output is not counted.
                    st.corrupt = true
                    break
                }
                let produced = end - start
                op = end
                kept = min(PNGStructure.keepTail, kept + produced)
                st.rawBytes += produced
                if status == .streamEnd {
                    st.streamEnded = true
                    PNGStructure.appendAfter(&st, buf, pos, to)
                    break
                }
                if st.rawBytes > limit {
                    st.rawCapped = true
                    break
                }
                if pos >= to && produced == PNGStructure.step {
                    // Output may still be pending with all input consumed.
                    first = true
                }
            }
        }
    }

    /// Width and height that reproduce the stored IHDR CRC, from the IDAT row count.
    ///
    /// An edited size with a stale CRC still carries the CRC of the true header.
    /// The inflated size fixes height for each width, so the search is one CRC
    /// per candidate width.
    private static func recoverSize(_ st: Structure, _ storedCRC: UInt32) -> (width: Int, height: Int)? {
        if st.rawCapped || st.corrupt || st.rawBytes == 0 || st.interlace != 0 { return nil }
        let head = Array("IHDR".utf8)
        func matches(_ width: Int) -> (width: Int, height: Int)? {
            let stride = rowStride(width: width, depth: st.depth, color: st.color)
            if stride == 0 || st.rawBytes % stride != 0 { return nil }
            let height = st.rawBytes / stride
            if height > 0xFFFF_FFFF { return nil }
            let body = head + ihdrBody(width: width, height: height, depth: st.depth, color: st.color, interlace: st.interlace)
            return CRC32.checksum(body) == storedCRC ? (width, height) : nil
        }
        if let hit = matches(st.width) { return hit }
        for width in 1...maxWidthSearch {
            if let hit = matches(width) { return hit }
        }
        return nil
    }
}

/// zlib `inflate()` for a zlib-wrapped stream, as a resumable state machine over caller-owned buffers.
///
/// It stops where zlib stops. With the output full it still reads the next code, block
/// header, or trailer when the input holds it, so an error right after the last byte
/// that fits is reported by the same call. A back reference that reaches before the
/// start of the output is only checked once there is room to write.
final class ZlibStream {
    enum Status {
        /// More input or more room is needed.
        case ok
        case streamEnd
        case dataError
        /// The header asks for a preset dictionary.
        case needDict
    }

    private enum Mode {
        case head, dictID, dict, type, stored, copy, table, lenLens, codeLens
        case len, lenExt, dist, distExt, match, lit, check, done, bad
    }

    private enum TableKind { case codes, lens, dists }

    // Table entry: code length in bits 0-3, extra bit count in 4-7, kind in 8-9, value from bit 16.
    private static let kindValue: UInt32 = 0
    private static let kindBase: UInt32 = 1 << 8
    private static let kindEnd: UInt32 = 2 << 8
    private static let kindInvalid: UInt32 = 3 << 8

    private static let lengthBase: [UInt32] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
    ]
    private static let lengthExtra: [UInt32] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ]
    private static let distBase: [UInt32] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097,
        6145, 8193, 12289, 16385, 24577,
    ]
    private static let distExtra: [UInt32] = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    ]
    private static let codeOrder: [Int] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    private var mode = Mode.head
    private var last = false
    private var hold: UInt64 = 0
    private var bits = 0
    private var length = 0
    private var offset = 0
    private var extra = 0
    private var nlen = 0
    private var ndist = 0
    private var ncode = 0
    private var have = 0
    private var lenBits = 1
    private var distBits = 1
    private var codeBits = 1
    private var total = 0
    private var adler: UInt32 = 1

    private let lenTable = UnsafeMutablePointer<UInt32>.allocate(capacity: 1 << 15)
    private let distTable = UnsafeMutablePointer<UInt32>.allocate(capacity: 1 << 15)
    private let codeTable = UnsafeMutablePointer<UInt32>.allocate(capacity: 1 << 7)
    private let lens = UnsafeMutablePointer<UInt8>.allocate(capacity: 320)

    deinit {
        lenTable.deallocate()
        distTable.deallocate()
        codeTable.deallocate()
        lens.deallocate()
    }

    /// Bytes written by every call so far.
    var totalOut: Int { total }

    /// zlib `inflate_table`. Returns the index width, or nil for a set zlib rejects: an
    /// over-subscribed one, or an incomplete one other than a single one-bit code.
    private static func build(
        _ lens: UnsafePointer<UInt8>, _ count: Int, _ kind: TableKind, _ table: UnsafeMutablePointer<UInt32>
    ) -> Int? {
        var counts = [Int](repeating: 0, count: 16)
        for i in 0..<count { counts[Int(lens[i])] += 1 }
        var maxLen = 15
        while maxLen >= 1 && counts[maxLen] == 0 { maxLen -= 1 }
        if maxLen == 0 {
            // No codes at all: zlib hands back one-bit entries. In the code length set they read as length 0.
            let entry: UInt32 = kind == .codes ? (kindValue | 1) : (kindInvalid | 1)
            table[0] = entry
            table[1] = entry
            return 1
        }
        var left = 1
        for len in 1...15 {
            left <<= 1
            left -= counts[len]
            if left < 0 { return nil }
        }
        if left > 0 && (kind == .codes || maxLen != 1) { return nil }

        var next = [Int](repeating: 0, count: 16)
        var code = 0
        for len in 1...15 {
            code = (code + counts[len - 1]) << 1
            next[len] = code
        }
        let size = 1 << maxLen
        if left > 0 {
            for i in 0..<size { table[i] = kindInvalid | 1 }
        }
        for sym in 0..<count {
            let len = Int(lens[sym])
            if len == 0 { continue }
            let c = next[len]
            next[len] += 1
            var rev = 0
            var tmp = c
            for _ in 0..<len {
                rev = (rev << 1) | (tmp & 1)
                tmp >>= 1
            }
            var entry = UInt32(len)
            switch kind {
            case .codes:
                entry |= kindValue | UInt32(sym) << 16
            case .lens:
                if sym < 256 {
                    entry |= kindValue | UInt32(sym) << 16
                } else if sym == 256 {
                    entry |= kindEnd
                } else if sym - 257 < 29 {
                    entry |= kindBase | lengthExtra[sym - 257] << 4 | lengthBase[sym - 257] << 16
                } else {
                    entry |= kindInvalid
                }
            case .dists:
                if sym < 30 {
                    entry |= kindBase | distExtra[sym] << 4 | distBase[sym] << 16
                } else {
                    entry |= kindInvalid
                }
            }
            var i = rev
            let stride = 1 << len
            while i < size {
                table[i] = entry
                i += stride
            }
        }
        return maxLen
    }

    private static let fixedLens: [UInt32] = {
        var lens = [UInt8](repeating: 8, count: 288)
        for i in 144..<256 { lens[i] = 9 }
        for i in 256..<280 { lens[i] = 7 }
        var table = [UInt32](repeating: 0, count: 512)
        table.withUnsafeMutableBufferPointer { t in
            lens.withUnsafeBufferPointer { l in
                _ = build(l.baseAddress!, 288, .lens, t.baseAddress!)
            }
        }
        return table
    }()

    private static let fixedDists: [UInt32] = {
        let lens = [UInt8](repeating: 5, count: 32)
        var table = [UInt32](repeating: 0, count: 32)
        table.withUnsafeMutableBufferPointer { t in
            lens.withUnsafeBufferPointer { l in
                _ = build(l.baseAddress!, 32, .dists, t.baseAddress!)
            }
        }
        return table
    }()

    /// One `inflate()` call. Reads `src[inPos..<inEnd]`, writes `dst[outPos..<outEnd]`, and moves both positions.
    ///
    /// `dst` must hold the last 32768 bytes of earlier output right before `outPos`.
    func run(
        _ src: UnsafePointer<UInt8>, _ inPos: inout Int, _ inEnd: Int,
        _ dst: UnsafeMutablePointer<UInt8>, _ outPos: inout Int, _ outEnd: Int
    ) -> Status {
        var hold = self.hold
        var bits = self.bits
        var pos = inPos
        var op = outPos
        let opStart = op
        var summed = op
        var status = Status.ok
        var starved = false

        // Pull input until `n` bits are held. False when the input runs out first.
        func need(_ n: Int) -> Bool {
            while bits < n {
                if pos >= inEnd { return false }
                hold |= UInt64(src[pos]) << UInt64(bits)
                pos += 1
                bits += 8
            }
            return true
        }
        // Pull what the input has, up to 32 bits.
        func top() {
            while bits < 32 && pos < inEnd {
                hold |= UInt64(src[pos]) << UInt64(bits)
                pos += 1
                bits += 8
            }
        }
        func drop(_ n: Int) {
            hold >>= UInt64(n)
            bits -= n
        }

        loop: while true {
            switch mode {
            case .head:
                guard need(16) else {
                    starved = true
                    break loop
                }
                let cmf = Int(hold & 0xFF)
                let flg = Int((hold >> 8) & 0xFF)
                if (cmf << 8 | flg) % 31 != 0 || cmf & 15 != 8 || cmf >> 4 > 7 {
                    mode = .bad
                    continue
                }
                drop(16)
                mode = flg & 0x20 != 0 ? .dictID : .type

            case .dictID:
                guard need(32) else {
                    starved = true
                    break loop
                }
                drop(32)
                mode = .dict

            case .dict:
                status = .needDict
                break loop

            case .type:
                if last {
                    drop(bits & 7)
                    mode = .check
                    continue
                }
                guard need(3) else {
                    starved = true
                    break loop
                }
                last = hold & 1 != 0
                switch (hold >> 1) & 3 {
                case 0:
                    mode = .stored
                case 1:
                    ZlibStream.fixedLens.withUnsafeBufferPointer { t in
                        lenTable.update(from: t.baseAddress!, count: 512)
                    }
                    ZlibStream.fixedDists.withUnsafeBufferPointer { t in
                        distTable.update(from: t.baseAddress!, count: 32)
                    }
                    lenBits = 9
                    distBits = 5
                    mode = .len
                case 2:
                    mode = .table
                default:
                    mode = .bad
                }
                drop(3)

            case .stored:
                drop(bits & 7)
                guard need(32) else {
                    starved = true
                    break loop
                }
                let len = Int(hold & 0xFFFF)
                let nlen = Int((hold >> 16) & 0xFFFF)
                if len != nlen ^ 0xFFFF {
                    mode = .bad
                    continue
                }
                drop(32)
                // Stored bytes are copied straight from the input, so whole bytes already pulled go back.
                pos -= bits >> 3
                hold = 0
                bits = 0
                length = len
                mode = .copy

            case .copy:
                if length > 0 {
                    let copy = min(length, min(inEnd - pos, outEnd - op))
                    if copy == 0 {
                        // Held bits are zero here, so nothing is handed back either way.
                        starved = pos >= inEnd
                        break loop
                    }
                    (dst + op).update(from: src + pos, count: copy)
                    pos += copy
                    op += copy
                    length -= copy
                    continue
                }
                mode = .type

            case .table:
                guard need(14) else {
                    starved = true
                    break loop
                }
                nlen = Int(hold & 31) + 257
                ndist = Int((hold >> 5) & 31) + 1
                ncode = Int((hold >> 10) & 15) + 4
                drop(14)
                if nlen > 286 || ndist > 30 {
                    mode = .bad
                    continue
                }
                have = 0
                mode = .lenLens

            case .lenLens:
                while have < ncode {
                    guard need(3) else {
                        starved = true
                        break loop
                    }
                    lens[ZlibStream.codeOrder[have]] = UInt8(hold & 7)
                    have += 1
                    drop(3)
                }
                while have < 19 {
                    lens[ZlibStream.codeOrder[have]] = 0
                    have += 1
                }
                guard let width = ZlibStream.build(lens, 19, .codes, codeTable) else {
                    mode = .bad
                    continue
                }
                codeBits = width
                have = 0
                mode = .codeLens

            case .codeLens:
                let mask = UInt64((1 << codeBits) - 1)
                while have < nlen + ndist {
                    top()
                    let e = codeTable[Int(hold & mask)]
                    let n = Int(e & 15)
                    if n > bits {
                        starved = true
                        break loop
                    }
                    let value = Int(e >> 16)
                    if value < 16 {
                        drop(n)
                        lens[have] = UInt8(value)
                        have += 1
                        continue
                    }
                    let more = value == 16 ? 2 : (value == 17 ? 3 : 7)
                    if bits < n + more {
                        starved = true
                        break loop
                    }
                    drop(n)
                    var fill: UInt8 = 0
                    if value == 16 {
                        if have == 0 {
                            mode = .bad
                            continue loop
                        }
                        fill = lens[have - 1]
                    }
                    let copy = (value == 18 ? 11 : 3) + Int(hold & UInt64((1 << more) - 1))
                    drop(more)
                    if have + copy > nlen + ndist {
                        mode = .bad
                        continue loop
                    }
                    for _ in 0..<copy {
                        lens[have] = fill
                        have += 1
                    }
                }
                // A block with no end-of-block code can never finish.
                if lens[256] == 0 {
                    mode = .bad
                    continue
                }
                guard let lw = ZlibStream.build(lens, nlen, .lens, lenTable),
                    let dw = ZlibStream.build(lens + nlen, ndist, .dists, distTable)
                else {
                    mode = .bad
                    continue
                }
                lenBits = lw
                distBits = dw
                mode = .len

            case .len:
                let lmask = UInt64((1 << lenBits) - 1)
                if inEnd - pos >= 8 && outEnd - op >= 258 {
                    // Whole codes with room to spare: no state can be left half read in here.
                    let dmask = UInt64((1 << distBits) - 1)
                    let lt = lenTable
                    let dt = distTable
                    let before = total - opStart
                    // Plain locals: the loop below must not go through the captured ones.
                    var h = hold
                    var b = bits
                    var p = pos
                    var o = op
                    fast: while true {
                        if b < 48 {
                            let word = UInt64(littleEndian: UnsafeRawPointer(src + p).loadUnaligned(as: UInt64.self))
                            h |= word << UInt64(b)
                            let taken = (63 - b) >> 3
                            p += taken
                            b += taken << 3
                        }
                        var e = lt[Int(h & lmask)]
                        var n = UInt64(e & 15)
                        h >>= n
                        b -= Int(n)
                        if e & 0x300 == 0 {
                            dst[o] = UInt8(truncatingIfNeeded: e >> 16)
                            o += 1
                            // A second literal fits in the bits already held.
                            e = lt[Int(h & lmask)]
                            if e & 0x300 == 0 {
                                n = UInt64(e & 15)
                                h >>= n
                                b -= Int(n)
                                dst[o] = UInt8(truncatingIfNeeded: e >> 16)
                                o += 1
                            }
                        } else if e & 0x300 == ZlibStream.kindBase {
                            var x = UInt64((e >> 4) & 15)
                            let len = Int(e >> 16) + Int(h & ((1 << x) - 1))
                            h >>= x
                            b -= Int(x)
                            let d = dt[Int(h & dmask)]
                            n = UInt64(d & 15)
                            h >>= n
                            b -= Int(n)
                            if d & 0x300 != ZlibStream.kindBase {
                                mode = .bad
                                break fast
                            }
                            x = UInt64((d >> 4) & 15)
                            let dist = Int(d >> 16) + Int(h & ((1 << x) - 1))
                            h >>= x
                            b -= Int(x)
                            if dist > before + o {
                                mode = .bad
                                break fast
                            }
                            var from = o - dist
                            if dist >= len {
                                (dst + o).update(from: dst + from, count: len)
                                o += len
                            } else {
                                let end = o + len
                                while o < end {
                                    dst[o] = dst[from]
                                    o += 1
                                    from += 1
                                }
                            }
                        } else if e & 0x300 == ZlibStream.kindEnd {
                            mode = .type
                            break fast
                        } else {
                            mode = .bad
                            break fast
                        }
                        if inEnd - p < 8 || outEnd - o < 258 { break fast }
                    }
                    hold = h
                    bits = b
                    pos = p
                    op = o
                    continue
                }
                top()
                let e = lenTable[Int(hold & lmask)]
                let n = Int(e & 15)
                if n > bits {
                    starved = true
                    break loop
                }
                drop(n)
                switch e & 0x300 {
                case ZlibStream.kindValue:
                    length = Int(e >> 16)
                    mode = .lit
                case ZlibStream.kindEnd:
                    mode = .type
                case ZlibStream.kindBase:
                    length = Int(e >> 16)
                    extra = Int((e >> 4) & 15)
                    mode = .lenExt
                default:
                    mode = .bad
                }

            case .lenExt:
                if extra > 0 {
                    guard need(extra) else {
                        starved = true
                        break loop
                    }
                    length += Int(hold & UInt64((1 << extra) - 1))
                    drop(extra)
                }
                mode = .dist

            case .dist:
                top()
                let e = distTable[Int(hold & UInt64((1 << distBits) - 1))]
                let n = Int(e & 15)
                if n > bits {
                    starved = true
                    break loop
                }
                drop(n)
                if e & 0x300 != ZlibStream.kindBase {
                    mode = .bad
                    continue
                }
                offset = Int(e >> 16)
                extra = Int((e >> 4) & 15)
                mode = .distExt

            case .distExt:
                if extra > 0 {
                    guard need(extra) else {
                        starved = true
                        break loop
                    }
                    offset += Int(hold & UInt64((1 << extra) - 1))
                    drop(extra)
                }
                mode = .match

            case .match:
                if op >= outEnd { break loop }
                if offset > total + (op - opStart) {
                    mode = .bad
                    continue
                }
                let copy = min(length, outEnd - op)
                var from = op - offset
                let end = op + copy
                while op < end {
                    dst[op] = dst[from]
                    op += 1
                    from += 1
                }
                length -= copy
                if length == 0 { mode = .len }

            case .lit:
                if op >= outEnd { break loop }
                dst[op] = UInt8(truncatingIfNeeded: length)
                op += 1
                mode = .len

            case .check:
                guard need(32) else {
                    starved = true
                    break loop
                }
                if op > summed {
                    adler = Adler32.checksum(UnsafeBufferPointer(start: dst + summed, count: op - summed), seed: adler)
                    summed = op
                }
                let stored = UInt32(truncatingIfNeeded: hold).byteSwapped
                if stored != adler {
                    mode = .bad
                    continue
                }
                drop(32)
                mode = .done

            case .done:
                status = .streamEnd
                break loop

            case .bad:
                status = .dataError
                break loop
            }
        }

        if !starved {
            // zlib pulls a byte only when it needs one, so it never holds a whole unread byte.
            let back = bits >> 3
            pos -= back
            bits -= back << 3
            hold &= (UInt64(1) << UInt64(bits)) - 1
        }
        if op > summed {
            adler = Adler32.checksum(UnsafeBufferPointer(start: dst + summed, count: op - summed), seed: adler)
        }
        total += op - opStart
        self.hold = hold
        self.bits = bits
        inPos = pos
        outPos = op
        return status
    }
}
