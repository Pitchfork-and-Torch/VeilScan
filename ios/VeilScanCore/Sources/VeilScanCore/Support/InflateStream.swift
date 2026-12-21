/// Raw DEFLATE decoder with the interface of Python `zlib.decompressobj(-15)`.
///
/// `zipfile` reads a member through bounded `decompress(data, max_length)` calls, and how
/// much input each call takes decides what it reads next. This decoder stops where zlib
/// 1.3 stops: it keeps decoding after the output is full until it holds a byte it cannot
/// write, and it reports a distance past the start of the output only when it has room
/// to write the match.
///
/// The whole input is in memory. Each call names how far it has been fed, which stands
/// for the chunks Python passes in.
final class InflateStream {
    private let data: [UInt8]
    /// True once the final block ended. Python `eof`.
    private(set) var eof = false
    /// Offset one past the last byte taken. Python `unconsumed_tail` starts here.
    private(set) var position: Int

    private enum Mode { case header, stored, coded }
    private var mode = Mode.header
    private var bitPos: Int
    private var fed: Int
    private var lastBlock = false
    private var storedLeft = 0
    private var pendingLiteral = -1
    private var matchLength = 0
    private var matchDistance = 0
    private var broken = false
    /// Bytes produced by earlier calls.
    private var total = 0
    /// The last bytes produced, at most `windowSize`.
    private var history: [UInt8] = []

    private static let windowSize = 32768
    private static let tableCapacity = 1 << 15
    private let litTable = UnsafeMutablePointer<UInt32>.allocate(capacity: InflateStream.tableCapacity)
    private let distTable = UnsafeMutablePointer<UInt32>.allocate(capacity: InflateStream.tableCapacity)
    private var litBits = 1
    private var distBits = 1

    // Table entry: value << 16 | extra bit count << 8 | kind << 4 | code length.
    private static let kindLiteral: UInt32 = 0
    private static let kindLength: UInt32 = 1
    private static let kindEnd: UInt32 = 2
    private static let kindInvalid: UInt32 = 3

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

    private static let fixedLiteralLengths: [UInt8] = {
        var lens = [UInt8](repeating: 8, count: 288)
        for i in 144..<256 { lens[i] = 9 }
        for i in 256..<280 { lens[i] = 7 }
        return lens
    }()

    /// The stream starts at `start` in `data`.
    init(_ data: [UInt8], start: Int = 0) {
        self.data = data
        let s = Swift.min(Swift.max(0, start), data.count)
        position = s
        fed = s
        bitPos = s * 8
    }

    deinit {
        litTable.deallocate()
        distTable.deallocate()
    }

    /// Python `decompress(chunk, max_length)`, where the chunk ends at `watermark`. A nil
    /// `maxLength` is unbounded. Throws `CodecError.corrupt` where zlib raises.
    func decompress(upTo watermark: Int, maxLength: Int?) throws -> [UInt8] {
        if broken { throw CodecError.corrupt }
        let (out, ok) = run(upTo: watermark, maxLength: maxLength)
        if !ok { throw CodecError.corrupt }
        return out
    }

    /// Python `flush()`: decode whatever the fed input still allows, with no output bound.
    /// zlib errors are dropped here, as Python drops them.
    func flush() -> [UInt8] {
        if broken || eof { return [] }
        return run(upTo: fed, maxLength: nil).0
    }

    private enum TableKind { case codeLengths, literal, distance }

    /// zlib `inflate_table`. False on an over-subscribed set, or an incomplete set that
    /// zlib does not accept (it allows one only for a single one-bit code).
    private static func buildTable(
        _ lens: UnsafePointer<UInt8>, _ n: Int, _ kind: TableKind, _ table: UnsafeMutablePointer<UInt32>, _ bits: inout Int
    ) -> Bool {
        var count = [Int](repeating: 0, count: 16)
        for i in 0..<n { count[Int(lens[i])] += 1 }
        var maxLen = 15
        while maxLen >= 1 && count[maxLen] == 0 { maxLen -= 1 }
        let invalid = kindInvalid << 4 | 1
        if maxLen == 0 {
            // No codes at all. zlib builds a table of invalid one-bit entries.
            table[0] = invalid
            table[1] = invalid
            bits = 1
            return true
        }
        var left = 1
        for len in 1...15 {
            left <<= 1
            left -= count[len]
            if left < 0 { return false }
        }
        if left > 0 && (kind == .codeLengths || maxLen != 1) { return false }

        var nextCode = [Int](repeating: 0, count: 16)
        var code = 0
        for len in 1...15 {
            code = (code + count[len - 1]) << 1
            nextCode[len] = code
        }
        let size = 1 << maxLen
        if left > 0 {
            for i in 0..<size { table[i] = invalid }
        }
        for sym in 0..<n where lens[sym] != 0 {
            let len = Int(lens[sym])
            let c = nextCode[len]
            nextCode[len] += 1
            var rev = 0
            var tmp = c
            for _ in 0..<len {
                rev = (rev << 1) | (tmp & 1)
                tmp >>= 1
            }
            var entry = UInt32(len)
            switch kind {
            case .codeLengths:
                entry |= UInt32(sym) << 16
            case .literal:
                if sym < 256 {
                    entry |= UInt32(sym) << 16
                } else if sym == 256 {
                    entry |= kindEnd << 4
                } else if sym < 286 {
                    entry |= UInt32(lengthBase[sym - 257]) << 16 | UInt32(lengthExtra[sym - 257]) << 8 | kindLength << 4
                } else {
                    entry |= kindInvalid << 4
                }
            case .distance:
                if sym < 30 {
                    entry |= UInt32(distBase[sym]) << 16 | UInt32(distExtra[sym]) << 8
                } else {
                    entry |= kindInvalid << 4
                }
            }
            var i = rev
            let step = 1 << len
            while i < size {
                table[i] = entry
                i += step
            }
        }
        bits = maxLen
        return true
    }

    /// `n` bits at bit offset `bit`, low bit first, zero past the end of the input. `n <= 32`.
    @inline(__always)
    private static func peek(_ p: UnsafePointer<UInt8>, _ count: Int, _ bit: Int, _ n: Int) -> Int {
        let byte = bit >> 3
        var v: UInt64 = 0
        if byte + 8 <= count {
            v = UInt64(littleEndian: UnsafeRawPointer(p + byte).loadUnaligned(as: UInt64.self))
        } else {
            var i = byte
            var shift: UInt64 = 0
            while i < count {
                v |= UInt64(p[i]) << shift
                shift &+= 8
                i += 1
            }
        }
        return Int(truncatingIfNeeded: (v >> UInt64(bit & 7)) & ((1 << UInt64(n)) - 1))
    }

    private enum Step { case proceed, stall, fail }

    /// Read a block header at `bitPos`. Nothing is kept unless the whole header was fed.
    private func blockHeader(_ p: UnsafePointer<UInt8>, _ count: Int, _ fedBits: Int) -> Step {
        var bit = bitPos
        func take(_ n: Int) -> Int {
            let v = InflateStream.peek(p, count, bit, n)
            bit += n
            return v
        }
        // An error counts only once every bit read up to it has been fed.
        func bad() -> Step { bit > fedBits ? .stall : .fail }

        let last = take(1)
        let type = take(2)
        if bit > fedBits { return .stall }
        switch type {
        case 0:
            bit = (bit + 7) & ~7
            let len = take(16)
            let nlen = take(16)
            if bit > fedBits { return .stall }
            if len != (~nlen & 0xFFFF) { return .fail }
            storedLeft = len
            mode = .stored
        case 1:
            var ok = InflateStream.fixedLiteralLengths.withUnsafeBufferPointer {
                InflateStream.buildTable($0.baseAddress!, 288, .literal, litTable, &litBits)
            }
            let five = [UInt8](repeating: 5, count: 32)
            ok = five.withUnsafeBufferPointer {
                InflateStream.buildTable($0.baseAddress!, 32, .distance, distTable, &distBits)
            } && ok
            if !ok { return .fail }
            mode = .coded
        case 2:
            let nlen = take(5) + 257
            let ndist = take(5) + 1
            let ncode = take(4) + 4
            if nlen > 286 || ndist > 30 { return bad() }
            var codeLens = [UInt8](repeating: 0, count: 19)
            for i in 0..<ncode { codeLens[InflateStream.codeOrder[i]] = UInt8(take(3)) }
            var codeBits = 1
            let built = codeLens.withUnsafeBufferPointer {
                InflateStream.buildTable($0.baseAddress!, 19, .codeLengths, litTable, &codeBits)
            }
            if !built { return bad() }
            var lens = [UInt8](repeating: 0, count: 320)
            var i = 0
            while i < nlen + ndist {
                let e = litTable[InflateStream.peek(p, count, bit, codeBits)]
                // zlib does not test for an invalid entry here; it reads as length zero.
                let sym = (e >> 4) & 15 == InflateStream.kindInvalid ? 0 : Int(e >> 16)
                bit += Int(e & 15)
                if sym < 16 {
                    lens[i] = UInt8(sym)
                    i += 1
                    continue
                }
                var value: UInt8 = 0
                var rep: Int
                if sym == 16 {
                    rep = 3 + take(2)
                    if i == 0 { return bad() }
                    value = lens[i - 1]
                } else if sym == 17 {
                    rep = 3 + take(3)
                } else {
                    rep = 11 + take(7)
                }
                if i + rep > nlen + ndist { return bad() }
                while rep > 0 {
                    lens[i] = value
                    i += 1
                    rep -= 1
                }
            }
            if lens[256] == 0 { return bad() }
            let ok = lens.withUnsafeBufferPointer { l -> Bool in
                InflateStream.buildTable(l.baseAddress!, nlen, .literal, litTable, &litBits)
                    && InflateStream.buildTable(l.baseAddress! + nlen, ndist, .distance, distTable, &distBits)
            }
            if !ok { return bad() }
            if bit > fedBits { return .stall }
            mode = .coded
        default:
            return .fail
        }
        lastBlock = last == 1
        bitPos = bit
        return .proceed
    }

    private func run(upTo watermark: Int, maxLength: Int?) -> ([UInt8], Bool) {
        fed = Swift.min(Swift.max(watermark, fed), data.count)
        let fedBits = fed * 8
        let prefix = history.count
        let room = maxLength ?? Int.max
        let cap = room > Int.max - prefix ? Int.max : prefix + room
        // The fast match copy writes up to 7 bytes past the output limit.
        let allocCap = cap > Int.max - 8 ? cap : cap + 8
        var buf = history
        buf.reserveCapacity(prefix + Swift.min(room, 1 << 16))
        var w = prefix
        var ok = true
        var stalled = false

        data.withUnsafeBufferPointer { input in
            guard let p = input.baseAddress else {
                stalled = true
                return
            }
            let count = input.count
            let lit = litTable
            let dist = distTable

            outer: while true {
                // Grow the buffer so the steps below can write up to 258 bytes at once.
                if buf.count - w < 512 && buf.count < allocCap {
                    let want = Swift.min(allocCap, Swift.max(buf.count * 2, prefix + (1 << 16)))
                    buf.append(contentsOf: repeatElement(0, count: want - buf.count))
                }
                let limit = Swift.min(cap, buf.count)

                if pendingLiteral >= 0 {
                    if w == cap { break outer }
                    buf[w] = UInt8(pendingLiteral)
                    w += 1
                    pendingLiteral = -1
                    continue
                }
                if matchLength > 0 {
                    if w == cap { break outer }
                    if matchDistance > total + (w - prefix) {
                        ok = false
                        break outer
                    }
                    let n = Swift.min(matchLength, limit - w)
                    buf.withUnsafeMutableBufferPointer { b in
                        let o = b.baseAddress!
                        var from = w - matchDistance
                        var to = w
                        let end = w + n
                        while to < end {
                            o[to] = o[from]
                            to += 1
                            from += 1
                        }
                    }
                    w += n
                    matchLength -= n
                    continue
                }

                switch mode {
                case .header:
                    if lastBlock {
                        eof = true
                        break outer
                    }
                    switch blockHeader(p, count, fedBits) {
                    case .proceed:
                        break
                    case .stall:
                        stalled = true
                        break outer
                    case .fail:
                        ok = false
                        break outer
                    }

                case .stored:
                    if storedLeft == 0 {
                        mode = .header
                        continue
                    }
                    let at = bitPos >> 3
                    if at >= fed {
                        stalled = true
                        break outer
                    }
                    if w == cap { break outer }
                    let n = Swift.min(storedLeft, fed - at, limit - w)
                    buf.withUnsafeMutableBufferPointer { b in
                        (b.baseAddress! + w).update(from: p + at, count: n)
                    }
                    w += n
                    bitPos += n * 8
                    storedLeft -= n

                case .coded:
                    let litMask = (1 << litBits) - 1
                    let distMask = (1 << distBits) - 1

                    // Fast loop: every symbol is fully fed and fits the buffer.
                    if (bitPos >> 3) + 16 <= fed && w + 258 <= limit {
                        let lastByte = fed - 16
                        let lastOut = limit - 258
                        var bit = bitPos
                        var state = 0
                        buf.withUnsafeMutableBufferPointer { b in
                            let o = b.baseAddress!
                            fast: while (bit >> 3) <= lastByte && w <= lastOut {
                                var hold = UInt64(littleEndian: UnsafeRawPointer(p + (bit >> 3)).loadUnaligned(as: UInt64.self)) >> UInt64(bit & 7)
                                var e = lit[Int(truncatingIfNeeded: hold) & litMask]
                                if e & 0xF0 == 0 {
                                    // Up to three literals fit the bits already loaded.
                                    o[w] = UInt8(truncatingIfNeeded: e >> 16)
                                    w += 1
                                    bit += Int(e & 15)
                                    hold >>= UInt64(e & 15)
                                    e = lit[Int(truncatingIfNeeded: hold) & litMask]
                                    if e & 0xF0 != 0 { continue fast }
                                    o[w] = UInt8(truncatingIfNeeded: e >> 16)
                                    w += 1
                                    bit += Int(e & 15)
                                    hold >>= UInt64(e & 15)
                                    e = lit[Int(truncatingIfNeeded: hold) & litMask]
                                    if e & 0xF0 != 0 { continue fast }
                                    o[w] = UInt8(truncatingIfNeeded: e >> 16)
                                    w += 1
                                    bit += Int(e & 15)
                                    continue fast
                                }
                                let kind = (e >> 4) & 15
                                var used = Int(e & 15)
                                hold >>= UInt64(e & 15)
                                if kind == InflateStream.kindEnd {
                                    bit += used
                                    state = 1
                                    break fast
                                }
                                if kind == InflateStream.kindInvalid {
                                    state = 2
                                    break fast
                                }
                                let lextra = Int((e >> 8) & 0xFF)
                                let length = Int(e >> 16) + (Int(truncatingIfNeeded: hold) & ((1 << lextra) - 1))
                                hold >>= UInt64(lextra)
                                used += lextra
                                let d = dist[Int(truncatingIfNeeded: hold) & distMask]
                                if (d >> 4) & 15 == InflateStream.kindInvalid {
                                    state = 2
                                    break fast
                                }
                                hold >>= UInt64(d & 15)
                                let dextra = Int((d >> 8) & 0xFF)
                                let distance = Int(d >> 16) + (Int(truncatingIfNeeded: hold) & ((1 << dextra) - 1))
                                used += Int(d & 15) + dextra
                                if distance > total + (w - prefix) {
                                    state = 2
                                    break fast
                                }
                                bit += used
                                var from = w - distance
                                let end = w + length
                                if distance >= 8 {
                                    // May write up to 7 bytes past `end`; the buffer has the slack.
                                    while w < end {
                                        (o + w).withMemoryRebound(to: UInt64.self, capacity: 1) { dst in
                                            dst.pointee = UnsafeRawPointer(o + from).loadUnaligned(as: UInt64.self)
                                        }
                                        w += 8
                                        from += 8
                                    }
                                    w = end
                                } else {
                                    while w < end {
                                        o[w] = o[from]
                                        w += 1
                                        from += 1
                                    }
                                }
                            }
                        }
                        bitPos = bit
                        if state == 1 {
                            mode = .header
                            continue
                        }
                        if state == 2 {
                            ok = false
                            break outer
                        }
                    }

                    // One symbol with every step checked against the fed input and the room.
                    let e = lit[InflateStream.peek(p, count, bitPos, litBits)]
                    let kind = (e >> 4) & 15
                    var bit = bitPos + Int(e & 15)
                    if bit > fedBits {
                        stalled = true
                        break outer
                    }
                    if kind == InflateStream.kindLiteral {
                        bitPos = bit
                        pendingLiteral = Int(e >> 16)
                    } else if kind == InflateStream.kindEnd {
                        bitPos = bit
                        mode = .header
                    } else if kind == InflateStream.kindInvalid {
                        ok = false
                        break outer
                    } else {
                        let lextra = Int((e >> 8) & 0xFF)
                        let length = Int(e >> 16) + InflateStream.peek(p, count, bit, lextra)
                        bit += lextra
                        if bit > fedBits {
                            stalled = true
                            break outer
                        }
                        let d = dist[InflateStream.peek(p, count, bit, distBits)]
                        bit += Int(d & 15)
                        if bit > fedBits {
                            stalled = true
                            break outer
                        }
                        if (d >> 4) & 15 == InflateStream.kindInvalid {
                            ok = false
                            break outer
                        }
                        let dextra = Int((d >> 8) & 0xFF)
                        let distance = Int(d >> 16) + InflateStream.peek(p, count, bit, dextra)
                        bit += dextra
                        if bit > fedBits {
                            stalled = true
                            break outer
                        }
                        bitPos = bit
                        matchLength = length
                        matchDistance = distance
                    }
                }
            }
        }

        if !ok { broken = true }
        position = stalled ? fed : (bitPos + 7) >> 3
        let produced = w - prefix
        let out = Array(buf[prefix..<w])
        total += produced
        if w > InflateStream.windowSize {
            history = Array(buf[(w - InflateStream.windowSize)..<w])
        } else {
            history = Array(buf[0..<w])
        }
        return (out, ok)
    }
}
