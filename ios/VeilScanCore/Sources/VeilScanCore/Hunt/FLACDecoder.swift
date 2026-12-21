// Native FLAC stream decoder with 16-bit output.
//
// The sample walks compare against PCM produced by the reference decoder (dr_flac inside miniaudio),
// so this follows its behavior on damaged streams as well as on valid ones: where a sync search
// resumes, which errors end the read, and how samples of any depth are narrowed to 16 bits.

/// FLAC to interleaved signed 16-bit PCM.
public enum FLACDecoder {
    /// Decodes a native FLAC stream (an ID3v2 prefix is skipped). Nil when the stream cannot be opened.
    /// Samples wider or narrower than 16 bits are scaled to 32 bits and the top 16 bits are kept.
    /// `frameLimit` stops the read once at least that many frames exist; the result is not cut to it.
    public static func decode(_ data: [UInt8], frameLimit: Int = Int.max) -> PCMAudio? {
        data.withUnsafeBufferPointer { buf -> PCMAudio? in
            guard let base = buf.baseAddress else { return nil }
            var stream = FLACStream(FLACBits(base: base, count: buf.count))
            guard stream.open() else { return nil }
            let samples = stream.readAll(frameLimit: frameLimit)
            return PCMAudio(samples: samples, channels: stream.channels, sampleRate: stream.sampleRate)
        }
    }
}

/// MSB-first bit reader over a byte buffer. A failed read leaves the position where it was.
private struct FLACBits {
    let base: UnsafePointer<UInt8>
    let count: Int
    let totalBits: Int
    var pos = 0

    init(base: UnsafePointer<UInt8>, count: Int) {
        self.base = base
        self.count = count
        self.totalBits = count * 8
    }

    /// The 64 bits starting at the current position, zero filled past the end of the data.
    @inline(__always)
    private func window() -> UInt64 {
        let byte = pos >> 3
        var w: UInt64
        if byte + 8 <= count {
            w = UInt64(bigEndian: UnsafeRawPointer(base + byte).loadUnaligned(as: UInt64.self))
        } else {
            w = 0
            var i = byte
            var shift = 56
            while i < count {
                w |= UInt64(base[i]) << UInt64(shift)
                shift -= 8
                i += 1
            }
        }
        return w << UInt64(pos & 7)
    }

    /// `n` in 1...32.
    @inline(__always)
    mutating func read(_ n: Int) -> UInt32? {
        if pos + n > totalBits { return nil }
        let v = UInt32(truncatingIfNeeded: window() >> UInt64(64 - n))
        pos += n
        return v
    }

    /// Two's complement value of `n` bits, `n` in 1...32.
    @inline(__always)
    mutating func readSigned(_ n: Int) -> Int32? {
        guard let v = read(n) else { return nil }
        if n >= 32 { return Int32(bitPattern: v) }
        let shift = UInt32(32 - n)
        return Int32(bitPattern: v << shift) >> Int32(shift)
    }

    /// Two's complement value of `n` bits, `n` in 1...64.
    mutating func readSigned64(_ n: Int) -> Int64? {
        var hi: UInt32 = 0
        var low = n
        if n > 32 {
            guard let h = read(n - 32) else { return nil }
            hi = h
            low = 32
        }
        guard let lo = read(low) else { return nil }
        let v = (UInt64(hi) << 32) | UInt64(lo)
        if n >= 64 { return Int64(bitPattern: v) }
        let shift = UInt64(64 - n)
        return Int64(bitPattern: v << shift) >> Int64(shift)
    }

    /// Count of zero bits before the next set bit. The set bit is consumed.
    @inline(__always)
    mutating func unary() -> UInt32? {
        var zeros = 0
        while true {
            let left = totalBits - pos
            if left <= 0 { return nil }
            let w = window()
            if w == 0 {
                let step = min(left, 64 - (pos & 7))
                zeros += step
                pos += step
                continue
            }
            let lead = w.leadingZeroBitCount
            zeros += lead
            pos += lead + 1
            return UInt32(truncatingIfNeeded: zeros)
        }
    }

    @inline(__always)
    mutating func alignToByte() {
        pos = (pos + 7) & ~7
    }
}

private struct FLACStream {
    private enum Kind {
        case constant
        case verbatim
        case fixed
        case lpc
    }

    private enum FrameResult {
        case decoded
        case checksumMismatch
        case failed
    }

    private static let fixedCoefficients: [[Int32]] = [
        [0, 0, 0, 0], [1, 0, 0, 0], [2, -1, 0, 0], [3, -3, 1, 0], [4, -6, 4, -1],
    ]
    private static let channelCounts = [1, 2, 3, 4, 5, 6, 7, 8, 2, 2, 2]
    private static let sampleRates = [0, 88200, 176400, 192000, 8000, 16000, 22050, 24000, 32000, 44100, 48000, 96000]
    private static let sampleSizes = [0, 8, 12, 255, 16, 20, 24, 32]

    private static let crc16Table: [UInt16] = {
        var table = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt16(i) << 8
            for _ in 0..<8 {
                c = (c & 0x8000) != 0 ? (c << 1) ^ 0x8005 : c << 1
            }
            table[i] = c
        }
        return table
    }()

    private var bits: FLACBits
    private(set) var channels = 0
    private(set) var sampleRate = 0
    /// Sample size from STREAMINFO. 32 selects the wide sample path for the whole stream.
    private var streamBits = 0

    private var blockSize = 0
    private var assignment = 0
    private var frameBits = 0
    private var frameStart = 0
    private var wasted = [Int](repeating: 0, count: 8)
    /// Decoded frames of the current block not yet handed out.
    private var remaining = 0

    private var narrow: [Int32] = []
    private var wide: [Int64] = []
    private var capacity = 0

    init(_ bits: FLACBits) {
        self.bits = bits
    }

    // MARK: Stream open

    private func be32(_ at: Int) -> UInt32 {
        let b = bits.base
        return (UInt32(b[at]) << 24) | (UInt32(b[at + 1]) << 16) | (UInt32(b[at + 2]) << 8) | UInt32(b[at + 3])
    }

    mutating func open() -> Bool {
        let n = bits.count
        let b = bits.base
        var p = 0
        while true {
            if p + 4 > n { return false }
            if b[p] == 0x49 && b[p + 1] == 0x44 && b[p + 2] == 0x33 {
                if p + 10 > n { return false }
                let raw = be32(p + 6)
                var size =
                    Int((raw & 0x7F00_0000) >> 3) | Int((raw & 0x007F_0000) >> 2) | Int((raw & 0x0000_7F00) >> 1)
                    | Int(raw & 0x0000_007F)
                if b[p + 5] & 0x10 != 0 { size += 10 }
                if p + 10 + size > n { return false }
                p += 10 + size
            } else {
                break
            }
        }
        if !(b[p] == 0x66 && b[p + 1] == 0x4C && b[p + 2] == 0x61 && b[p + 3] == 0x43) { return false }
        p += 4
        if p + 4 > n { return false }
        let head = be32(p)
        if (head & 0x7F00_0000) >> 24 != 0 || head & 0x00FF_FFFF != 34 { return false }
        p += 4
        if p + 34 > n { return false }
        let props = (UInt64(be32(p + 10)) << 32) | UInt64(be32(p + 14))
        sampleRate = Int((props >> 44) & 0xFFFFF)
        channels = Int((props >> 41) & 0x7) + 1
        streamBits = Int((props >> 36) & 0x1F) + 1
        capacity = Int(be32(p) & 0xFFFF)
        p += 34
        resize()

        if head & 0x8000_0000 != 0 {
            bits.pos = p * 8
            return true
        }

        // The reference walks the remaining blocks from absolute offset 42, ID3 prefix or not.
        var running = 42
        var recover = false
        while true {
            if running + 4 > n { return false }
            let blockHead = be32(running)
            running += 4
            let size = Int(blockHead & 0x00FF_FFFF)
            if size > n - running {
                recover = true
                break
            }
            var invalid = false
            switch (blockHead & 0x7F00_0000) >> 24 {
            case 2: invalid = size < 4
            case 3: invalid = size % 18 != 0
            case 5: invalid = size < 396
            case 6: invalid = size < 32
            case 127: invalid = true
            default: break
            }
            if invalid {
                recover = true
                break
            }
            running += size
            if blockHead & 0x8000_0000 != 0 { break }
        }
        if recover {
            // A broken block list falls back to a frame search right after STREAMINFO,
            // and the stream only opens when that finds a frame.
            bits.pos = 42 * 8
            return readAndDecodeNextFrame()
        }
        bits.pos = running * 8
        return true
    }

    private mutating func resize() {
        let need = max(capacity, 1) * channels
        if streamBits == 32 {
            if wide.count < need { wide = [Int64](repeating: 0, count: need) }
        } else if narrow.count < need {
            narrow = [Int32](repeating: 0, count: need)
        }
    }

    // MARK: Read loop

    /// The reference reads in calls of 4096 samples. An error ends the whole read only when it
    /// lands on a call that produced nothing; otherwise the next call searches for a frame again.
    mutating func readAll(frameLimit: Int) -> [Int16] {
        var out: [Int16] = []
        let perCall = 4096 / channels
        var total = 0
        while total < frameLimit {
            var want = perCall
            var got = 0
            while want > 0 {
                if remaining == 0 {
                    if !readAndDecodeNextFrame() { break }
                } else {
                    let take = min(want, remaining)
                    emit(first: blockSize - remaining, count: take, into: &out)
                    got += take
                    want -= take
                    remaining -= take
                }
            }
            if got == 0 { break }
            total += got
        }
        return out
    }

    private mutating func readAndDecodeNextFrame() -> Bool {
        while true {
            if !readFrameHeader() { return false }
            switch decodeFrame() {
            case .decoded: return true
            case .checksumMismatch: continue
            case .failed: return false
            }
        }
    }

    // MARK: Frame header

    /// Finds the next byte-aligned sync code and leaves the position after its 14 bits.
    private mutating func seekSync() -> Bool {
        bits.alignToByte()
        let b = bits.base
        let n = bits.count
        var i = bits.pos >> 3
        while true {
            if i >= n { return false }
            if b[i] != 0xFF {
                i += 1
                continue
            }
            if i + 1 >= n { return false }
            if b[i + 1] & 0xFC == 0xF8 {
                frameStart = i
                bits.pos = i * 8 + 14
                return true
            }
            i += 1
        }
    }

    private func crc8(from start: Int, to end: Int) -> UInt8 {
        var c: UInt8 = 0
        var i = start
        while i < end {
            c ^= bits.base[i]
            for _ in 0..<8 {
                c = (c & 0x80) != 0 ? (c << 1) ^ 0x07 : c << 1
            }
            i += 1
        }
        return c
    }

    private func crc16(from start: Int, to end: Int) -> UInt16 {
        var c: UInt16 = 0
        let b = bits.base
        FLACStream.crc16Table.withUnsafeBufferPointer { table in
            var i = start
            while i < end {
                c = (c << 8) ^ table[Int(UInt8(truncatingIfNeeded: c >> 8) ^ b[i])]
                i += 1
            }
        }
        return c
    }

    /// A rejected header resumes the sync search at the next byte boundary after the bits read so
    /// far, not one byte after the rejected sync code.
    private mutating func readFrameHeader() -> Bool {
        while true {
            if !seekSync() { return false }
            guard let reserved = bits.read(1) else { return false }
            if reserved == 1 { continue }
            guard bits.read(1) != nil else { return false }
            guard let sizeCode = bits.read(4) else { return false }
            if sizeCode == 0 { continue }
            guard let rateCode = bits.read(4) else { return false }
            guard let channelCode = bits.read(4) else { return false }
            if channelCode > 10 { continue }
            guard let depthCode = bits.read(3) else { return false }
            if depthCode == 3 { continue }
            guard let reserved2 = bits.read(1) else { return false }
            if reserved2 == 1 { continue }

            // Frame or sample number: only its length matters here.
            guard let lead = bits.read(8) else { return false }
            if lead & 0x80 != 0 {
                var extra: Int
                if lead & 0xE0 == 0xC0 {
                    extra = 1
                } else if lead & 0xF0 == 0xE0 {
                    extra = 2
                } else if lead & 0xF8 == 0xF0 {
                    extra = 3
                } else if lead & 0xFC == 0xF8 {
                    extra = 4
                } else if lead & 0xFE == 0xFC {
                    extra = 5
                } else if lead == 0xFE {
                    extra = 6
                } else {
                    continue
                }
                while extra > 0 {
                    guard bits.read(8) != nil else { return false }
                    extra -= 1
                }
            }

            var size: Int
            switch sizeCode {
            case 1: size = 192
            case 2...5: size = 576 << Int(sizeCode - 2)
            case 6:
                guard let v = bits.read(8) else { return false }
                size = Int(v) + 1
            case 7:
                guard let v = bits.read(16) else { return false }
                if v == 0xFFFF { return false }
                size = Int(v) + 1
            default: size = 256 << Int(sizeCode - 8)
            }

            switch rateCode {
            case 0...11: break
            case 12: guard bits.read(8) != nil else { return false }
            case 13, 14: guard bits.read(16) != nil else { return false }
            default: continue
            }

            var depth = FLACStream.sampleSizes[Int(depthCode)]
            if depth == 0 { depth = streamBits }
            if streamBits < 32 {
                if depth == 32 { return false }
            } else if depth != 32 {
                return false
            }

            let headerEnd = bits.pos >> 3
            guard let stored = bits.read(8) else { return false }
            if UInt8(truncatingIfNeeded: stored) != crc8(from: frameStart, to: headerEnd) { continue }

            blockSize = size
            assignment = Int(channelCode)
            frameBits = depth
            return true
        }
    }

    // MARK: Frame body

    private mutating func decodeFrame() -> FrameResult {
        remaining = 0
        if FLACStream.channelCounts[assignment] != channels { return .failed }
        if blockSize > capacity {
            capacity = blockSize
            resize()
        }
        for ch in 0..<channels {
            let ok = streamBits == 32 ? decodeWideSubframe(ch) : decodeSubframe(ch)
            if !ok { return .failed }
        }
        let padding = (8 - (bits.pos & 7)) & 7
        if padding > 0 {
            guard bits.read(padding) != nil else { return .failed }
        }
        let actual = crc16(from: frameStart, to: bits.pos >> 3)
        guard let stored = bits.read(16) else { return .failed }
        if UInt16(truncatingIfNeeded: stored) != actual { return .checksumMismatch }
        remaining = blockSize
        return .decoded
    }

    /// Subframe type, predictor order, and sample size after the side channel bit and wasted bits.
    private mutating func subframeHeader(_ ch: Int, limit: Int) -> (kind: Kind, order: Int, bps: Int)? {
        guard let header = bits.read(8) else { return nil }
        if header & 0x80 != 0 { return nil }
        let type = Int(header & 0x7E) >> 1
        var kind = Kind.constant
        var order = 0
        if type == 0 {
            kind = .constant
        } else if type == 1 {
            kind = .verbatim
        } else if type & 0x20 != 0 {
            kind = .lpc
            order = (type & 0x1F) + 1
        } else if type & 0x08 != 0 {
            kind = .fixed
            order = type & 0x07
            if order > 4 { return nil }
        } else {
            return nil
        }
        var waste = 0
        if header & 1 == 1 {
            guard let zeros = bits.unary() else { return nil }
            // The reference keeps this count in one byte.
            waste = Int(UInt8(truncatingIfNeeded: zeros) &+ 1)
        }
        wasted[ch] = waste
        var bps = frameBits
        if (assignment == 8 || assignment == 10) && ch == 1 {
            bps += 1
        } else if assignment == 9 && ch == 0 {
            bps += 1
        }
        if waste >= bps { return nil }
        bps -= waste
        if bps > limit { return nil }
        if blockSize < order { return nil }
        return (kind, order, bps)
    }

    /// Bit width of `x`, the form the reference uses to pick 64-bit prediction.
    private static func bitWidth(_ x: Int) -> Int {
        var v = x
        var r = 0
        while v > 0 {
            r += 1
            v >>= 1
        }
        return r
    }

    private mutating func decodeSubframe(_ ch: Int) -> Bool {
        guard let (kind, order, bps) = subframeHeader(ch, limit: 32) else { return false }
        let size = blockSize
        let offset = ch * size
        var reader = bits
        defer { bits = reader }
        return narrow.withUnsafeMutableBufferPointer { all -> Bool in
            guard let dst = all.baseAddress.map({ $0 + offset }) else { return false }
            switch kind {
            case .constant:
                guard let v = reader.readSigned(bps) else { return false }
                for i in 0..<size { dst[i] = v }
                return true
            case .verbatim:
                for i in 0..<size {
                    guard let v = reader.readSigned(bps) else { return false }
                    dst[i] = v
                }
                return true
            case .fixed:
                for i in 0..<order {
                    guard let v = reader.readSigned(bps) else { return false }
                    dst[i] = v
                }
                return FLACStream.fixedCoefficients[order].withUnsafeBufferPointer { c in
                    FLACStream.residual(
                        &reader, dst, bps: bps, size: size, order: order, shift: 0, precision: 4,
                        coefficients: c.baseAddress!)
                }
            case .lpc:
                for i in 0..<order {
                    guard let v = reader.readSigned(bps) else { return false }
                    dst[i] = v
                }
                guard let rawPrecision = reader.read(4) else { return false }
                if rawPrecision == 15 { return false }
                let precision = Int(rawPrecision) + 1
                guard let shift = reader.readSigned(5) else { return false }
                if shift < 0 { return false }
                var coefficients = [Int32](repeating: 0, count: 32)
                for i in 0..<order {
                    guard let v = reader.readSigned(precision) else { return false }
                    coefficients[i] = v
                }
                return coefficients.withUnsafeBufferPointer { c in
                    FLACStream.residual(
                        &reader, dst, bps: bps, size: size, order: order, shift: Int(shift), precision: precision,
                        coefficients: c.baseAddress!)
                }
            }
        }
    }

    /// Partitioned Rice residual plus prediction. Sums wrap the way the reference's C integers do.
    private static func residual(
        _ reader: inout FLACBits, _ dst: UnsafeMutablePointer<Int32>, bps: Int, size: Int, order: Int, shift: Int,
        precision: Int, coefficients: UnsafePointer<Int32>
    ) -> Bool {
        guard let method = reader.read(2) else { return false }
        if method > 1 { return false }
        guard let rawPartitionOrder = reader.read(4) else { return false }
        let partitionOrder = Int(rawPartitionOrder)
        if size & ((1 << partitionOrder) - 1) != 0 { return false }
        if (size >> partitionOrder) < order { return false }
        let use64 = bps + precision + bitWidth(order) > 32
        let wideShift = Int64(shift)
        let narrowShift = Int32(shift)
        var at = order
        var inPartition = (size >> partitionOrder) - order
        var partitionsLeft = 1 << partitionOrder
        while true {
            guard let rawParam = reader.read(method == 0 ? 4 : 5) else { return false }
            let escape: UInt32 = method == 0 ? 15 : 31
            let end = at + inPartition
            if rawParam != escape {
                let k = Int(rawParam)
                let kShift = UInt32(k)
                while at < end {
                    guard let zeros = reader.unary() else { return false }
                    var u = zeros &<< kShift
                    if k > 0 {
                        guard let low = reader.read(k) else { return false }
                        u |= low
                    }
                    u = (u >> 1) ^ (0 &- (u & 1))
                    var prediction: Int32 = 0
                    if order > 0 {
                        if use64 {
                            var sum: Int64 = 0
                            for j in 0..<order { sum &+= Int64(coefficients[j]) &* Int64(dst[at - 1 - j]) }
                            prediction = Int32(truncatingIfNeeded: sum >> wideShift)
                        } else {
                            var sum: Int32 = 0
                            for j in 0..<order { sum &+= coefficients[j] &* dst[at - 1 - j] }
                            prediction = sum >> narrowShift
                        }
                    }
                    dst[at] = Int32(bitPattern: u) &+ prediction
                    at += 1
                }
            } else {
                guard let rawWidth = reader.read(5) else { return false }
                let width = Int(rawWidth)
                while at < end {
                    var value: Int32 = 0
                    if width > 0 {
                        guard let v = reader.readSigned(width) else { return false }
                        value = v
                    }
                    if use64 {
                        var sum: Int64 = 0
                        for j in 0..<order { sum &+= Int64(coefficients[j]) &* Int64(dst[at - 1 - j]) }
                        value = value &+ Int32(truncatingIfNeeded: sum >> wideShift)
                    } else {
                        var sum: Int32 = 0
                        for j in 0..<order { sum &+= coefficients[j] &* dst[at - 1 - j] }
                        value = value &+ (sum >> narrowShift)
                    }
                    dst[at] = value
                    at += 1
                }
            }
            if partitionsLeft == 1 { break }
            partitionsLeft -= 1
            if partitionOrder != 0 { inPartition = size >> partitionOrder }
        }
        return true
    }

    // MARK: 32-bit streams

    private mutating func decodeWideSubframe(_ ch: Int) -> Bool {
        guard let (kind, order, bps) = subframeHeader(ch, limit: 33) else { return false }
        let size = blockSize
        let offset = ch * size
        var reader = bits
        defer { bits = reader }
        return wide.withUnsafeMutableBufferPointer { all -> Bool in
            guard let dst = all.baseAddress.map({ $0 + offset }) else { return false }
            switch kind {
            case .constant:
                guard let v = reader.readSigned64(bps) else { return false }
                for i in 0..<size { dst[i] = v }
                return true
            case .verbatim:
                for i in 0..<size {
                    guard let v = reader.readSigned64(bps) else { return false }
                    dst[i] = v
                }
                return true
            case .fixed:
                for i in 0..<order {
                    guard let v = reader.readSigned64(bps) else { return false }
                    dst[i] = v
                }
                return FLACStream.wideResidual(
                    &reader, dst, bps: bps, size: size, order: order, shift: 0,
                    coefficients: FLACStream.fixedCoefficients[order])
            case .lpc:
                for i in 0..<order {
                    guard let v = reader.readSigned64(bps) else { return false }
                    dst[i] = v
                }
                guard let rawPrecision = reader.read(4) else { return false }
                if rawPrecision == 15 { return false }
                let precision = Int(rawPrecision) + 1
                guard let shift = reader.readSigned(5) else { return false }
                if shift < 0 { return false }
                var coefficients = [Int32](repeating: 0, count: 32)
                for i in 0..<order {
                    guard let v = reader.readSigned(precision) else { return false }
                    coefficients[i] = v
                }
                return FLACStream.wideResidual(
                    &reader, dst, bps: bps, size: size, order: order, shift: Int(shift), coefficients: coefficients)
            }
        }
    }

    /// Residual for 32-bit streams. Here the reference rejects out-of-range codes and samples.
    private static func wideResidual(
        _ reader: inout FLACBits, _ dst: UnsafeMutablePointer<Int64>, bps: Int, size: Int, order: Int, shift: Int,
        coefficients: [Int32]
    ) -> Bool {
        guard let method = reader.read(2) else { return false }
        if method > 1 { return false }
        guard let rawPartitionOrder = reader.read(4) else { return false }
        let partitionOrder = Int(rawPartitionOrder)
        if size & ((1 << partitionOrder) - 1) != 0 { return false }
        if (size >> partitionOrder) < order { return false }
        let minSample = -(Int64(1) << Int64(bps - 1))
        let maxSample = -(minSample + 1)
        let wideShift = Int64(shift)
        var at = order
        var inPartition = (size >> partitionOrder) - order
        var partitionsLeft = 1 << partitionOrder
        while true {
            guard let rawParam = reader.read(method == 0 ? 4 : 5) else { return false }
            let escape: UInt32 = method == 0 ? 15 : 31
            let end = at + inPartition
            var width = 0
            if rawParam == escape {
                guard let rawWidth = reader.read(5) else { return false }
                width = Int(rawWidth)
            }
            let k = Int(rawParam)
            while at < end {
                var value: Int32 = 0
                if rawParam != escape {
                    guard let zeros = reader.unary() else { return false }
                    var low: UInt32 = 0
                    if k > 0 {
                        guard let v = reader.read(k) else { return false }
                        low = v
                    }
                    if zeros > (0xFFFF_FFFF as UInt32) >> UInt32(k) { return false }
                    let code = (zeros << UInt32(k)) | low
                    if code == 0xFFFF_FFFF { return false }
                    value = Int32(code >> 1)
                    if code & 1 != 0 { value = -value - 1 }
                } else if width > 0 {
                    guard let v = reader.readSigned(width) else { return false }
                    value = v
                }
                var sum: Int64 = 0
                for j in 0..<order { sum &+= Int64(coefficients[j]) &* dst[at - 1 - j] }
                let sample = (sum >> wideShift) &+ Int64(value)
                if sample < minSample || sample > maxSample { return false }
                dst[at] = sample
                at += 1
            }
            if partitionsLeft == 1 { break }
            partitionsLeft -= 1
            if partitionOrder != 0 { inPartition = size >> partitionOrder }
        }
        return true
    }

    // MARK: 16-bit output

    @inline(__always)
    private static func high16(_ v: UInt32) -> Int16 {
        Int16(truncatingIfNeeded: v >> 16)
    }

    private func emit(first: Int, count: Int, into out: inout [Int16]) {
        if streamBits == 32 {
            emitWide(first: first, count: count, into: &out)
            return
        }
        let size = blockSize
        let unused = UInt32(32 - frameBits)
        out.reserveCapacity(out.count + count * channels)
        narrow.withUnsafeBufferPointer { src in
            if channels != 2 {
                for i in first..<(first + count) {
                    for ch in 0..<channels {
                        let v = UInt32(bitPattern: src[ch * size + i]) << (unused + UInt32(wasted[ch]))
                        out.append(FLACStream.high16(v))
                    }
                }
                return
            }
            let shift0 = unused + UInt32(wasted[0])
            let shift1 = unused + UInt32(wasted[1])
            for i in first..<(first + count) {
                let a = UInt32(bitPattern: src[i])
                let b = UInt32(bitPattern: src[size + i])
                var left: UInt32
                var right: UInt32
                switch assignment {
                case 8:
                    // A side channel with no bits left carries nothing, so both outputs are the other channel.
                    left = a << shift0
                    right = shift1 == 32 ? left : left &- (b << shift1)
                case 9:
                    right = b << shift1
                    left = shift0 == 32 ? right : right &+ (a << shift0)
                case 10:
                    let side = b << UInt32(wasted[1])
                    let mid = ((a << UInt32(wasted[0])) << 1) | (side & 1)
                    left = (mid &+ side) << (unused - 1)
                    right = (mid &- side) << (unused - 1)
                default:
                    left = a << shift0
                    right = b << shift1
                }
                out.append(FLACStream.high16(left))
                out.append(FLACStream.high16(right))
            }
        }
    }

    private func emitWide(first: Int, count: Int, into out: inout [Int16]) {
        let size = blockSize
        out.reserveCapacity(out.count + count * channels)
        wide.withUnsafeBufferPointer { src in
            if channels != 2 {
                for i in first..<(first + count) {
                    for ch in 0..<channels {
                        let v = UInt64(bitPattern: src[ch * size + i]) << UInt64(wasted[ch])
                        out.append(Int16(truncatingIfNeeded: Int32(truncatingIfNeeded: v) >> 16))
                    }
                }
                return
            }
            for i in first..<(first + count) {
                var a = UInt64(bitPattern: src[i]) << UInt64(wasted[0])
                let b = UInt64(bitPattern: src[size + i]) << UInt64(wasted[1])
                var left: Int32
                var right: Int32
                switch assignment {
                case 8:
                    left = Int32(truncatingIfNeeded: a)
                    right = Int32(truncatingIfNeeded: a &- b)
                case 9:
                    left = Int32(truncatingIfNeeded: a &+ b)
                    right = Int32(truncatingIfNeeded: b)
                case 10:
                    a = (a << 1) | (b & 1)
                    left = Int32(truncatingIfNeeded: Int64(bitPattern: a &+ b) >> 1)
                    right = Int32(truncatingIfNeeded: Int64(bitPattern: a &- b) >> 1)
                default:
                    left = Int32(truncatingIfNeeded: a)
                    right = Int32(truncatingIfNeeded: b)
                }
                out.append(Int16(truncatingIfNeeded: left >> 16))
                out.append(Int16(truncatingIfNeeded: right >> 16))
            }
        }
    }
}
