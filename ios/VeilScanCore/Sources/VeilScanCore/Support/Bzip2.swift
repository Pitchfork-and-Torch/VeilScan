/// bzip2 decoder. Port of the libbzip2 1.0.8 decompressor, with the call semantics of
/// Python `bz2.BZ2Decompressor`.
///
/// The stopping rules follow the reference closely, because the hunt probes arbitrary byte
/// ranges and reports what opens: a damaged stream fails at the same input byte, a stream
/// cut short yields the same readable part, and `max_length` stops at the same place.
public enum Bzip2 {
    /// Python `bz2.BZ2Decompressor().decompress(data, max_length=limit)`: one stream, bytes
    /// after its end left unused (`consumed` marks where they start).
    ///
    /// The output never grows past `limit` bytes; nil is unbounded.
    public static func decode(_ data: [UInt8], limit: Int? = nil) -> CodecResult {
        let engine = Bzip2Decompressor(data)
        do {
            let out = try engine.decompress(upTo: data.count, maxLength: limit)
            return CodecResult(
                output: out,
                finished: engine.eof,
                failed: false,
                overLimit: !engine.eof && !engine.needsInput,
                consumed: engine.position
            )
        } catch {
            return CodecResult(output: [], finished: false, failed: true, overLimit: false, consumed: engine.position)
        }
    }

    /// Python `bz2.BZ2File(io.BytesIO(data))` read to its end: every concatenated stream,
    /// with bytes after the last one ignored when they do not start a stream.
    ///
    /// With `limit`, the read follows `readCapped`: at most `limit` bytes are kept, and
    /// `overLimit` is set when the file holds more.
    public static func decodeFile(_ data: [UInt8], limit: Int? = nil) -> CodecResult {
        let file = DecompressedFile(data: data) { Bzip2Decompressor(data, start: $0) }
        return file.readResult(limit: limit)
    }
}

/// Python `bz2.BZ2Decompressor` over a fixed buffer.
///
/// Python feeds the decompressor one chunk at a time. Here the whole input is in memory and
/// each call names how far the input has been "fed" (`upTo`), so a caller that mirrors
/// Python's chunked reads gets the same result at every step without copying.
public final class Bzip2Decompressor: StreamDecompressor {
    private let data: [UInt8]
    public private(set) var eof = false
    public private(set) var needsInput = true
    /// Offset one past the last input byte libbzip2 would have taken so far.
    public private(set) var position: Int

    private enum Unit {
        case block(end: Int)
        case streamEnd(end: Int)
        case error(at: Int)
        case truncated
    }

    private enum Stage { case needUnit, output, idle }

    private var stage = Stage.needUnit
    /// The next block or stream trailer, decoded ahead of the fed input.
    private var pending: Unit?
    private var broken = false
    private var headerDone = false
    private var bitPos: Int
    private var blockSize100k = 0

    /// Inverse BWT vector, `100000 * blockSize100k` words, allocated at the first block.
    private var tt: UnsafeMutablePointer<UInt32>?
    private var ttCapacity = 0
    private var saveNblock = 0
    private var origPtr = 0
    private var randomised = false
    private var storedBlockCRC: UInt32 = 0
    private var calcBlockCRC: UInt32 = 0
    private var storedCombinedCRC: UInt32 = 0
    private var calcCombinedCRC: UInt32 = 0

    // Run-length output state, named as in libbzip2.
    private var outCh: UInt8 = 0
    private var outLen = 0
    private var nblockUsed = 0
    private var k0 = 0
    private var tPos: UInt32 = 0
    private var rNToGo = 0
    private var rTPos = 0

    private static let maxSelectors = 2 + 900_000 / 50
    private static let fastBits = 10

    private let selector = UnsafeMutablePointer<UInt8>.allocate(capacity: Bzip2Decompressor.maxSelectors)
    private let selectorMtf = UnsafeMutablePointer<UInt8>.allocate(capacity: Bzip2Decompressor.maxSelectors)
    private let lens = UnsafeMutablePointer<UInt8>.allocate(capacity: 6 * 258)
    private let limit = UnsafeMutablePointer<Int32>.allocate(capacity: 6 * 23)
    private let base = UnsafeMutablePointer<Int32>.allocate(capacity: 6 * 23)
    private let perm = UnsafeMutablePointer<Int32>.allocate(capacity: 6 * 258)
    private let minLens = UnsafeMutablePointer<Int32>.allocate(capacity: 6)
    private let fast = UnsafeMutablePointer<UInt16>.allocate(capacity: 6 << Bzip2Decompressor.fastBits)
    private let seqToUnseq = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
    private let mtf = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
    private let unzftab = UnsafeMutablePointer<Int>.allocate(capacity: 256)

    public init(_ data: [UInt8], start: Int = 0) {
        self.data = data
        let s = Swift.min(Swift.max(0, start), data.count)
        self.position = s
        self.bitPos = s * 8
        perm.initialize(repeating: 0, count: 6 * 258)
        limit.initialize(repeating: 0, count: 6 * 23)
        base.initialize(repeating: 0, count: 6 * 23)
    }

    deinit {
        selector.deallocate()
        selectorMtf.deallocate()
        lens.deallocate()
        limit.deallocate()
        base.deallocate()
        perm.deallocate()
        minLens.deallocate()
        fast.deallocate()
        seqToUnseq.deallocate()
        mtf.deallocate()
        unzftab.deallocate()
        tt?.deallocate()
    }

    private static let crcTable: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i) << 24
            for _ in 0..<8 {
                c = (c & 0x8000_0000) != 0 ? (c << 1) ^ 0x04C1_1DB7 : c << 1
            }
            t[i] = c
        }
        return t
    }()

    private static let rNums: [Int32] = [
        619, 720, 127, 481, 931, 816, 813, 233, 566, 247, 985, 724, 205, 454, 863, 491,
        741, 242, 949, 214, 733, 859, 335, 708, 621, 574, 73, 654, 730, 472, 419, 436,
        278, 496, 867, 210, 399, 680, 480, 51, 878, 465, 811, 169, 869, 675, 611, 697,
        867, 561, 862, 687, 507, 283, 482, 129, 807, 591, 733, 623, 150, 238, 59, 379,
        684, 877, 625, 169, 643, 105, 170, 607, 520, 932, 727, 476, 693, 425, 174, 647,
        73, 122, 335, 530, 442, 853, 695, 249, 445, 515, 909, 545, 703, 919, 874, 474,
        882, 500, 594, 612, 641, 801, 220, 162, 819, 984, 589, 513, 495, 799, 161, 604,
        958, 533, 221, 400, 386, 867, 600, 782, 382, 596, 414, 171, 516, 375, 682, 485,
        911, 276, 98, 553, 163, 354, 666, 933, 424, 341, 533, 870, 227, 730, 475, 186,
        263, 647, 537, 686, 600, 224, 469, 68, 770, 919, 190, 373, 294, 822, 808, 206,
        184, 943, 795, 384, 383, 461, 404, 758, 839, 887, 715, 67, 618, 276, 204, 918,
        873, 777, 604, 560, 951, 160, 578, 722, 79, 804, 96, 409, 713, 940, 652, 934,
        970, 447, 318, 353, 859, 672, 112, 785, 645, 863, 803, 350, 139, 93, 354, 99,
        820, 908, 609, 772, 154, 274, 580, 184, 79, 626, 630, 742, 653, 282, 762, 623,
        680, 81, 927, 626, 789, 125, 411, 521, 938, 300, 821, 78, 343, 175, 128, 250,
        170, 774, 972, 275, 999, 639, 495, 78, 352, 126, 857, 956, 358, 619, 580, 124,
        737, 594, 701, 612, 669, 112, 134, 694, 363, 992, 809, 743, 168, 974, 944, 375,
        748, 52, 600, 747, 642, 182, 862, 81, 344, 805, 988, 739, 511, 655, 814, 334,
        249, 515, 897, 955, 664, 981, 649, 113, 974, 459, 893, 228, 433, 837, 553, 268,
        926, 240, 102, 654, 459, 51, 686, 754, 806, 760, 493, 403, 415, 394, 687, 700,
        946, 670, 656, 610, 738, 392, 760, 799, 887, 653, 978, 321, 576, 617, 626, 502,
        894, 679, 243, 440, 680, 879, 194, 572, 640, 724, 926, 56, 204, 700, 707, 151,
        457, 449, 797, 195, 791, 558, 945, 679, 297, 59, 87, 824, 713, 663, 412, 693,
        342, 606, 134, 108, 571, 364, 631, 212, 174, 643, 304, 329, 343, 97, 430, 751,
        497, 314, 983, 374, 822, 928, 140, 206, 73, 263, 980, 736, 876, 478, 430, 305,
        170, 514, 364, 692, 829, 82, 855, 953, 676, 246, 369, 970, 294, 750, 807, 827,
        150, 790, 288, 923, 804, 378, 215, 828, 592, 281, 565, 555, 710, 82, 896, 831,
        547, 261, 524, 462, 293, 465, 502, 56, 661, 821, 976, 991, 658, 869, 905, 758,
        745, 193, 768, 550, 608, 933, 378, 286, 215, 979, 792, 961, 61, 688, 793, 644,
        986, 403, 106, 366, 905, 644, 372, 567, 466, 434, 645, 210, 389, 550, 919, 135,
        780, 773, 635, 389, 707, 100, 626, 958, 165, 504, 920, 176, 193, 713, 857, 265,
        203, 50, 668, 108, 645, 990, 626, 197, 510, 357, 358, 850, 858, 364, 936, 638,    ]

    /// `decompress(data, max_length)` where `data` is the input between the previous `upTo`
    /// and this one. Throws `CodecError.corrupt` where Python raises `OSError`.
    public func decompress(upTo watermark: Int, maxLength: Int?) throws -> [UInt8] {
        if eof { throw CodecError.endOfStream }
        if broken { throw CodecError.corrupt }
        let fed = Swift.min(Swift.max(watermark, position), data.count)
        var blocks = OutputBlocks(maxLength: maxLength)
        var out = [UInt8](repeating: 0, count: blocks.next())
        var size = 0
        var streamEnd = false

        calls: while true {
            // One BZ2_bzDecompress call with the current output block.
            decode: while true {
                if stage == .output {
                    let corrupt = emit(&out, &size)
                    if corrupt {
                        broken = true
                        throw CodecError.corrupt
                    }
                    if nblockUsed == saveNblock + 1 && outLen == 0 {
                        calcBlockCRC = ~calcBlockCRC
                        if calcBlockCRC != storedBlockCRC {
                            broken = true
                            throw CodecError.corrupt
                        }
                        calcCombinedCRC = (calcCombinedCRC << 1) | (calcCombinedCRC >> 31)
                        calcCombinedCRC ^= calcBlockCRC
                        stage = .needUnit
                    } else {
                        break decode
                    }
                }
                if pending == nil {
                    pending = data.withUnsafeBufferPointer { decodeUnit($0) }
                }
                switch pending! {
                case .truncated:
                    position = fed
                    break decode
                case .error(let at):
                    if at > fed {
                        position = fed
                        break decode
                    }
                    position = at
                    broken = true
                    throw CodecError.corrupt
                case .streamEnd(let end):
                    if end > fed {
                        position = fed
                        break decode
                    }
                    position = end
                    pending = nil
                    stage = .idle
                    if calcCombinedCRC != storedCombinedCRC {
                        broken = true
                        throw CodecError.corrupt
                    }
                    streamEnd = true
                    break decode
                case .block(let end):
                    if end > fed {
                        position = fed
                        break decode
                    }
                    position = end
                    pending = nil
                    stage = .output
                }
            }
            // The loop of CPython `decompress_buf`. It tests for spent input before it
            // tests for a full output block, so a stream cut at the end of a block can
            // stop with part of that block still undelivered.
            if streamEnd {
                eof = true
                break calls
            } else if position == fed {
                break calls
            } else if size == out.count {
                if size == blocks.maxLength { break calls }
                out.append(contentsOf: [UInt8](repeating: 0, count: blocks.next()))
            }
        }
        out.removeLast(out.count - size)
        needsInput = eof ? false : position == fed
        return out
    }

    // MARK: - Output (unRLE_obuf_to_output_FAST)

    /// Write run-length decoded bytes of the current block into `out[size...]`.
    /// True when the block is damaged.
    private func emit(_ out: inout [UInt8], _ size: inout Int) -> Bool {
        let nblockPP = saveNblock + 1
        var outCh = self.outCh
        var outLen = self.outLen
        var used = self.nblockUsed
        var k0 = self.k0
        var tPos = self.tPos
        var crc = self.calcBlockCRC
        var pos = size
        var corrupt = false
        let bound = UInt32(100_000 * blockSize100k)

        guard let tt = self.tt else { return true }
        out.withUnsafeMutableBufferPointer { dst in
            do {
                Bzip2Decompressor.crcTable.withUnsafeBufferPointer { table in
                    let end = dst.count
                    if randomised {
                        var rNToGo = self.rNToGo
                        var rTPos = self.rTPos
                        Bzip2Decompressor.rNums.withUnsafeBufferPointer { rNums in
                            @inline(__always) func next() -> Int {
                                if tPos >= bound {
                                    corrupt = true
                                    return 0
                                }
                                tPos = tt[Int(tPos)]
                                var c = Int(tPos & 0xFF)
                                tPos >>= 8
                                if rNToGo == 0 {
                                    rNToGo = Int(rNums[rTPos])
                                    rTPos += 1
                                    if rTPos == 512 { rTPos = 0 }
                                }
                                rNToGo -= 1
                                if rNToGo == 1 { c ^= 1 }
                                return c
                            }
                            loop: while true {
                                while true {
                                    if pos == end { break loop }
                                    if outLen == 0 { break }
                                    dst[pos] = outCh
                                    crc = (crc << 8) ^ table[Int((crc >> 24) ^ UInt32(outCh))]
                                    outLen -= 1
                                    pos += 1
                                }
                                if used == nblockPP { break loop }
                                if used > nblockPP {
                                    corrupt = true
                                    break loop
                                }
                                outLen = 1
                                outCh = UInt8(truncatingIfNeeded: k0)
                                var k1 = next()
                                used += 1
                                if corrupt { break loop }
                                if used == nblockPP { continue }
                                if k1 != k0 {
                                    k0 = k1
                                    continue
                                }
                                outLen = 2
                                k1 = next()
                                used += 1
                                if corrupt { break loop }
                                if used == nblockPP { continue }
                                if k1 != k0 {
                                    k0 = k1
                                    continue
                                }
                                outLen = 3
                                k1 = next()
                                used += 1
                                if corrupt { break loop }
                                if used == nblockPP { continue }
                                if k1 != k0 {
                                    k0 = k1
                                    continue
                                }
                                k1 = next()
                                used += 1
                                outLen = k1 + 4
                                k0 = next()
                                used += 1
                                if corrupt { break loop }
                            }
                        }
                        self.rNToGo = rNToGo
                        self.rTPos = rTPos
                    } else {
                        @inline(__always) func next() -> Int {
                            if tPos >= bound {
                                corrupt = true
                                return 0
                            }
                            tPos = tt[Int(tPos)]
                            let c = Int(tPos & 0xFF)
                            tPos >>= 8
                            return c
                        }
                        // The three entry points of the C loop: finish a run, write the
                        // single pending byte, or start the next run.
                        enum Step { case run, one, start }
                        var step: Step = outLen > 0 ? .run : .start
                        loop: while true {
                            switch step {
                            case .run:
                                while outLen > 1 {
                                    if pos == end { break loop }
                                    dst[pos] = outCh
                                    crc = (crc << 8) ^ table[Int((crc >> 24) ^ UInt32(outCh))]
                                    outLen -= 1
                                    pos += 1
                                }
                                step = .one
                            case .one:
                                if pos == end {
                                    outLen = 1
                                    break loop
                                }
                                dst[pos] = outCh
                                crc = (crc << 8) ^ table[Int((crc >> 24) ^ UInt32(outCh))]
                                pos += 1
                                step = .start
                            case .start:
                                // Literal bytes with no repeat are the common case.
                                while used < nblockPP && pos < end {
                                    let k1 = next()
                                    if corrupt { break loop }
                                    used += 1
                                    if k1 == k0 {
                                        outCh = UInt8(truncatingIfNeeded: k0)
                                        if used == nblockPP {
                                            step = .one
                                            continue loop
                                        }
                                        step = .run
                                        outLen = 2
                                        var k2 = next()
                                        used += 1
                                        if corrupt { break loop }
                                        if used == nblockPP { continue loop }
                                        if k2 != k0 {
                                            k0 = k2
                                            continue loop
                                        }
                                        outLen = 3
                                        k2 = next()
                                        used += 1
                                        if corrupt { break loop }
                                        if used == nblockPP { continue loop }
                                        if k2 != k0 {
                                            k0 = k2
                                            continue loop
                                        }
                                        k2 = next()
                                        used += 1
                                        outLen = k2 + 4
                                        k0 = next()
                                        used += 1
                                        if corrupt { break loop }
                                        continue loop
                                    }
                                    let ch = UInt8(truncatingIfNeeded: k0)
                                    k0 = k1
                                    dst[pos] = ch
                                    crc = (crc << 8) ^ table[Int((crc >> 24) ^ UInt32(ch))]
                                    pos += 1
                                }
                                if used > nblockPP {
                                    corrupt = true
                                    break loop
                                }
                                if used == nblockPP {
                                    outLen = 0
                                    break loop
                                }
                                // No room: libbzip2 still reads the next symbol and leaves
                                // one byte pending.
                                outCh = UInt8(truncatingIfNeeded: k0)
                                let k1 = next()
                                if corrupt { break loop }
                                used += 1
                                if k1 != k0 {
                                    k0 = k1
                                    step = .one
                                    continue loop
                                }
                                if used == nblockPP {
                                    step = .one
                                    continue loop
                                }
                                step = .run
                                outLen = 2
                                var k2 = next()
                                used += 1
                                if corrupt { break loop }
                                if used == nblockPP { continue loop }
                                if k2 != k0 {
                                    k0 = k2
                                    continue loop
                                }
                                outLen = 3
                                k2 = next()
                                used += 1
                                if corrupt { break loop }
                                if used == nblockPP { continue loop }
                                if k2 != k0 {
                                    k0 = k2
                                    continue loop
                                }
                                k2 = next()
                                used += 1
                                outLen = k2 + 4
                                k0 = next()
                                used += 1
                                if corrupt { break loop }
                            }
                        }
                    }
                }
            }
        }
        self.outCh = outCh
        self.outLen = outLen
        self.nblockUsed = used
        self.k0 = k0
        self.tPos = tPos
        self.calcBlockCRC = crc
        size = pos
        return corrupt
    }

    // MARK: - Block decoding (BZ2_decompress)

    /// Bits `bit ..< bit + n` of the input, zero past its end. `n` is at most 32.
    @inline(__always)
    private static func peek(_ p: UnsafePointer<UInt8>, _ count: Int, _ bit: Int, _ n: Int) -> Int {
        let byte = bit >> 3
        var v: UInt64 = 0
        if byte + 8 <= count {
            v = UInt64(bigEndian: UnsafeRawPointer(p + byte).loadUnaligned(as: UInt64.self))
        } else {
            var i = byte
            var shift: UInt64 = 56
            while i < count {
                v |= UInt64(p[i]) << shift
                shift &-= 8
                i += 1
            }
        }
        return Int(truncatingIfNeeded: (v << UInt64(bit & 7)) >> UInt64(64 - n))
    }

    /// Decode the stream header if it is still ahead, then one block or the stream trailer.
    ///
    /// libbzip2 takes input a byte at a time and only when it needs the next bit, so the
    /// byte where it reports an error, or finishes a block, is the byte that holds the last
    /// bit it read. Bits past the end of the input read as zero here; a result that used any
    /// of them is reported as `truncated`, which is where libbzip2 would wait for input.
    private func decodeUnit(_ input: UnsafeBufferPointer<UInt8>) -> Unit {
        guard let p = input.baseAddress else { return .truncated }
        let count = input.count
        let endBits = count * 8
        var bit = bitPos

        func stop() -> Unit {
            bit > endBits ? .truncated : .error(at: (bit + 7) >> 3)
        }
        @inline(__always) func take(_ n: Int) -> Int {
            let v = Bzip2Decompressor.peek(p, count, bit, n)
            bit += n
            return v
        }

        if !headerDone {
            for want in [0x42, 0x5A, 0x68] where take(8) != want { return stop() }
            let level = take(8)
            if level < 0x31 || level > 0x39 { return stop() }
            if bit > endBits { return .truncated }
            blockSize100k = level - 0x30
            headerDone = true
            bitPos = bit
        }

        let first = take(8)
        if first == 0x17 {
            for want in [0x72, 0x45, 0x38, 0x50, 0x90] where take(8) != want { return stop() }
            let crc = UInt32(take(32))
            if bit > endBits { return .truncated }
            storedCombinedCRC = crc
            bitPos = bit
            return .streamEnd(end: (bit + 7) >> 3)
        }
        if first != 0x31 { return stop() }
        for want in [0x41, 0x59, 0x26, 0x53, 0x59] where take(8) != want { return stop() }

        storedBlockCRC = UInt32(take(32))
        randomised = take(1) == 1
        origPtr = take(24)
        if origPtr > 10 + 100_000 * blockSize100k { return stop() }

        // Symbol map.
        var nInUse = 0
        let inUse16 = take(16)
        for i in 0..<16 where inUse16 & (0x8000 >> i) != 0 {
            let row = take(16)
            for j in 0..<16 where row & (0x8000 >> j) != 0 {
                seqToUnseq[nInUse] = UInt8(i * 16 + j)
                nInUse += 1
            }
        }
        if nInUse == 0 { return stop() }
        let alphaSize = nInUse + 2

        // Selectors.
        let nGroups = take(3)
        if nGroups < 2 || nGroups > 6 { return stop() }
        var nSelectors = take(15)
        if nSelectors < 1 { return stop() }
        for i in 0..<nSelectors {
            var j = 0
            while true {
                if take(1) == 0 { break }
                j += 1
                if j >= nGroups { return stop() }
            }
            // libbzip2 reads selectors past its table size and ignores them.
            if i < Bzip2Decompressor.maxSelectors { selectorMtf[i] = UInt8(j) }
        }
        if bit > endBits { return .truncated }
        if nSelectors > Bzip2Decompressor.maxSelectors { nSelectors = Bzip2Decompressor.maxSelectors }
        do {
            var pos: [UInt8] = [0, 1, 2, 3, 4, 5]
            for i in 0..<nSelectors {
                var v = Int(selectorMtf[i])
                let tmp = pos[v]
                while v > 0 {
                    pos[v] = pos[v - 1]
                    v -= 1
                }
                pos[0] = tmp
                selector[i] = tmp
            }
        }

        // Code lengths.
        for t in 0..<nGroups {
            var curr = take(5)
            for i in 0..<alphaSize {
                while true {
                    if curr < 1 || curr > 20 { return stop() }
                    if take(1) == 0 { break }
                    curr += take(1) == 0 ? 1 : -1
                }
                lens[t * 258 + i] = UInt8(curr)
            }
        }
        if bit > endBits { return .truncated }

        // Decode tables (BZ2_hbCreateDecodeTables), plus a lookup table for short codes.
        let fastBits = Bzip2Decompressor.fastBits
        for t in 0..<nGroups {
            var minLen = 32
            var maxLen = 0
            for i in 0..<alphaSize {
                let l = Int(lens[t * 258 + i])
                if l > maxLen { maxLen = l }
                if l < minLen { minLen = l }
            }
            var pp = 0
            for i in minLen...maxLen {
                for j in 0..<alphaSize where Int(lens[t * 258 + j]) == i {
                    perm[t * 258 + pp] = Int32(j)
                    pp += 1
                }
            }
            let b = t * 23
            for i in 0..<23 {
                base[b + i] = 0
                limit[b + i] = 0
            }
            for i in 0..<alphaSize { base[b + Int(lens[t * 258 + i]) + 1] += 1 }
            for i in 1..<23 { base[b + i] += base[b + i - 1] }
            var vec: Int32 = 0
            for i in minLen...maxLen {
                vec += base[b + i + 1] - base[b + i]
                limit[b + i] = vec - 1
                vec <<= 1
            }
            if minLen + 1 <= maxLen {
                for i in (minLen + 1)...maxLen {
                    base[b + i] = ((limit[b + i - 1] + 1) << 1) - base[b + i]
                }
            }
            minLens[t] = Int32(minLen)

            let f = t << fastBits
            for v in 0..<(1 << fastBits) {
                var entry: UInt16 = 0
                var zn = minLen
                while zn <= fastBits {
                    let zvec = Int32(v >> (fastBits - zn))
                    if zvec <= limit[b + zn] {
                        let idx = zvec - base[b + zn]
                        if idx >= 0 && idx < 258 {
                            entry = UInt16(Int(perm[t * 258 + Int(idx)]) << 5 | zn)
                        }
                        break
                    }
                    zn += 1
                }
                fast[f + v] = entry
            }
        }

        // MTF values.
        let nblockMAX = 100_000 * blockSize100k
        if ttCapacity < nblockMAX {
            tt?.deallocate()
            tt = UnsafeMutablePointer<UInt32>.allocate(capacity: nblockMAX)
            ttCapacity = nblockMAX
        }
        let tt = self.tt!
        let fast = self.fast
        let limit = self.limit
        let base = self.base
        let perm = self.perm
        let mtf = self.mtf
        let unzftab = self.unzftab
        let seqToUnseq = self.seqToUnseq
        let selector = self.selector
        let minLens = self.minLens
        let EOB = nInUse + 1
        unzftab.initialize(repeating: 0, count: 256)
        for i in 0..<256 { mtf[i] = UInt8(i) }
        var nblock = 0
        var failed = false

        var groupNo = -1
        var groupPos = 0
        var gFast = 0
        var gLimit = 0
        var gPerm = 0
        var gMinLen = 0

        // GET_MTF_VAL. Negative when the block is damaged or the input ran out.
        @inline(__always) func symbol() -> Int {
            if groupPos == 0 {
                groupNo += 1
                if groupNo >= nSelectors || bit > endBits { return -1 }
                groupPos = 50
                let g = Int(selector[groupNo])
                gFast = g << fastBits
                gLimit = g * 23
                gPerm = g * 258
                gMinLen = Int(minLens[g])
            }
            groupPos -= 1
            let v = Bzip2Decompressor.peek(p, count, bit, 20)
            let e = Int(fast[gFast + (v >> (20 - fastBits))])
            if e != 0 {
                bit += e & 31
                return e >> 5
            }
            var zn = gMinLen
            while true {
                if zn > 20 {
                    // The 21st bit is read before the length test.
                    bit += 21
                    return -1
                }
                let zvec = Int32(v >> (20 - zn))
                if zvec <= limit[gLimit + zn] {
                    bit += zn
                    let idx = zvec - base[gLimit + zn]
                    if idx < 0 || idx >= 258 { return -1 }
                    return Int(perm[gPerm + Int(idx)])
                }
                zn += 1
            }
        }

        var nextSym = symbol()
        decode: while true {
            if nextSym < 0 {
                failed = true
                break decode
            }
            if nextSym == EOB { break decode }
            if nextSym <= 1 {
                var es = -1
                var n = 1
                repeat {
                    if n >= 2 * 1024 * 1024 {
                        failed = true
                        break decode
                    }
                    es += (nextSym + 1) * n
                    n *= 2
                    nextSym = symbol()
                } while nextSym == 0 || nextSym == 1
                if nextSym < 0 {
                    failed = true
                    break decode
                }
                es += 1
                let uc = seqToUnseq[Int(mtf[0])]
                unzftab[Int(uc)] += es
                if nblock + es > nblockMAX {
                    failed = true
                    break decode
                }
                let word = UInt32(uc)
                var i = nblock
                nblock += es
                while i < nblock {
                    tt[i] = word
                    i += 1
                }
            } else {
                if nblock >= nblockMAX {
                    failed = true
                    break decode
                }
                let nn = nextSym - 1
                let uc = mtf[nn]
                (mtf + 1).update(from: UnsafePointer(mtf), count: nn)
                mtf[0] = uc
                let ch = seqToUnseq[Int(uc)]
                unzftab[Int(ch)] += 1
                tt[nblock] = UInt32(ch)
                nblock += 1
                nextSym = symbol()
            }
        }
        if failed { return stop() }
        if bit > endBits { return .truncated }
        if origPtr >= nblock { return stop() }

        // Inverse BWT vector. The range tests of the C code cannot fail here: the counts
        // in `unzftab` always add up to `nblock`.
        var cftab = [Int](repeating: 0, count: 257)
        for i in 1...256 { cftab[i] = unzftab[i - 1] + cftab[i - 1] }
        cftab.withUnsafeMutableBufferPointer { cftab in
            for i in 0..<nblock {
                let uc = Int(tt[i] & 0xFF)
                tt[cftab[uc]] |= UInt32(i) << 8
                cftab[uc] += 1
            }
        }

        saveNblock = nblock
        outLen = 0
        outCh = 0
        calcBlockCRC = 0xFFFF_FFFF
        tPos = tt[origPtr] >> 8
        nblockUsed = 0
        tPos = tt[Int(tPos)]
        k0 = Int(tPos & 0xFF)
        tPos >>= 8
        nblockUsed += 1
        if randomised {
            rNToGo = Int(Bzip2Decompressor.rNums[0]) - 1
            rTPos = 1
            if rNToGo == 1 { k0 ^= 1 }
        }
        bitPos = bit
        return .block(end: (bit + 7) >> 3)
    }
}
