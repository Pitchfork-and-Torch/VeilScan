/// Whether Pillow 13 can load the pixel data of a PNG, without producing the pixels.
///
/// Pillow hands the IDAT bytes to zlib one piece at a time and asks for one scanline per
/// call, so whether a damaged stream is noticed depends on where the pieces end and on
/// how far zlib reads past the last scanline. This follows both: `ZipDecode.c` for the
/// scanline loop and zlib's `inflate` for the points where a call stops.
final class PillowPNGLoad {
    enum Outcome {
        /// The piece was used up and the image is not complete.
        case more
        /// The decoder reported the end of the image.
        case done
        /// The decoder reported an error, or can never finish.
        case failed
    }

    /// Pillow reads at most this many bytes of a chunk per decoder call (`ImageFile.MAXBLOCK`).
    static let blockSize = 65536

    private enum Mode {
        case head, dictionaryID, dictionary, type, stored, copy, table, lengthLengths, codeLengths
        case symbol, literal, lengthExtra, distance, distanceExtra, match, check, done, bad
    }

    private enum Status {
        case ok, streamEnd, needDictionary, dataError
    }

    private static let windowSize = 32768
    private static let noSymbol = 0xFFF

    private static let lengthBase: [Int] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227,
        258,
    ]
    private static let lengthExtra: [Int] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ]
    private static let distanceBase: [Int] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097,
        6145, 8193, 12289, 16385, 24577,
    ]
    private static let distanceExtra: [Int] = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    ]
    private static let lengthOrder: [Int] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    // Adam7, as `ZipDecode.c` tabulates it.
    private static let passOffset = [7, 3, 3, 1, 1, 0, 0]
    private static let passStartRow = [0, 0, 4, 0, 2, 0, 1]
    private static let passColumnStep = [8, 8, 4, 4, 2, 2, 1]
    private static let passRowStep = [8, 8, 8, 4, 4, 2, 2]

    // Scanline bookkeeping.
    private let width: Int
    private let height: Int
    private let bitsPerPixel: Int
    private let interlaced: Bool
    private var pass = 0
    private var row = 0
    private var rowLength: Int
    private var rowFill = 0
    private var rowFilter: UInt8 = 0

    // Inflate state.
    private var mode = Mode.head
    private var hold: UInt64 = 0
    private var bits = 0
    private var last = false
    private var length = 0
    private var offset = 0
    private var extra = 0
    private var literalCount = 0
    private var distanceCount = 0
    private var lengthCodeCount = 0
    private var have = 0
    private var total = 0
    private var produced = 0
    private var adlerLow: UInt32 = 1
    private var adlerHigh: UInt32 = 0
    private var adlerPending = 0

    private var input: UnsafePointer<UInt8>
    private var pos = 0
    private var end = 0

    private let window: UnsafeMutablePointer<UInt8>
    private let lengths: UnsafeMutablePointer<UInt8>
    private let codeTable: UnsafeMutablePointer<UInt16>
    private let literalTable: UnsafeMutablePointer<UInt16>
    private let distanceTable: UnsafeMutablePointer<UInt16>
    private var codeMask = 1
    private var literalMask = 1
    private var distanceMask = 1

    /// `input` must stay valid for the life of the object. `bitsPerPixel` is the PNG
    /// sample depth times the samples per pixel.
    init(input: UnsafePointer<UInt8>, width: Int, height: Int, bitsPerPixel: Int, interlaced: Bool) {
        self.input = input
        self.width = width
        self.height = height
        self.bitsPerPixel = bitsPerPixel
        self.interlaced = interlaced
        rowLength = (bitsPerPixel * width + 7) / 8
        window = .allocate(capacity: Self.windowSize)
        lengths = .allocate(capacity: 320)
        codeTable = .allocate(capacity: 1 << 7)
        literalTable = .allocate(capacity: 1 << 15)
        distanceTable = .allocate(capacity: 1 << 15)
        window.initialize(repeating: 0, count: Self.windowSize)
        lengths.initialize(repeating: 0, count: 320)
        codeTable.initialize(repeating: 0, count: 1 << 7)
        literalTable.initialize(repeating: 0, count: 1 << 15)
        distanceTable.initialize(repeating: 0, count: 1 << 15)
        if interlaced { rowLength = passRowLength(0) }
    }

    deinit {
        window.deallocate()
        lengths.deallocate()
        codeTable.deallocate()
        literalTable.deallocate()
        distanceTable.deallocate()
    }

    private func passRowLength(_ pass: Int) -> Int {
        let pixels = (width + Self.passOffset[pass]) / Self.passColumnStep[pass]
        return (pixels * bitsPerPixel + 7) / 8
    }

    /// One `decoder.decode(bytes)` call on `input[from..<to]`.
    func feed(from: Int, to: Int) -> Outcome {
        pos = from
        end = to
        while pos < end {
            let before = pos
            let status = inflate(space: rowLength + 1 - rowFill)
            if status == .dataError { return .failed }
            // zlib reports a call that moved nothing as an error.
            if status == .ok && produced == 0 && pos == before { return .failed }
            rowFill += produced
            if rowFill < rowLength + 1 {
                // A stream that ended inside a scanline, or wants a preset dictionary,
                // never yields the rest.
                if status != .ok { return .failed }
                break
            }
            if rowFilter > 4 { return .failed }
            rowFill = 0
            if interlaced {
                row += Self.passRowStep[pass]
                while row >= height || rowLength <= 0 {
                    pass += 1
                    if pass == 7 {
                        row = height
                        break
                    }
                    row = Self.passStartRow[pass]
                    rowLength = passRowLength(pass)
                }
            } else {
                row += 1
            }
            if row >= height || status == .streamEnd { return .done }
        }
        return .more
    }

    // MARK: - zlib

    @inline(__always)
    private func need(_ count: Int) -> Bool {
        while bits < count {
            if pos >= end { return false }
            hold |= UInt64(input[pos]) << UInt64(bits)
            pos += 1
            bits += 8
        }
        return true
    }

    @inline(__always)
    private func drop(_ count: Int) {
        hold >>= UInt64(count)
        bits -= count
    }

    /// The table entry for the next code, or nil when the input ends before the code does.
    @inline(__always)
    private func peek(_ table: UnsafeMutablePointer<UInt16>, _ mask: Int) -> Int? {
        while true {
            let entry = Int(table[Int(truncatingIfNeeded: hold) & mask])
            if entry & 15 <= bits { return entry }
            if pos >= end { return nil }
            hold |= UInt64(input[pos]) << UInt64(bits)
            pos += 1
            bits += 8
        }
    }

    @inline(__always)
    private func emit(_ byte: UInt8) {
        if produced == 0 && rowFill == 0 { rowFilter = byte }
        window[total & (Self.windowSize - 1)] = byte
        total += 1
        produced += 1
        adlerLow &+= UInt32(byte)
        adlerHigh &+= adlerLow
        adlerPending += 1
        if adlerPending == 5552 {
            adlerLow %= 65521
            adlerHigh %= 65521
            adlerPending = 0
        }
    }

    /// zlib's `inflate_table` acceptance rules. Returns the index mask, or nil for a set
    /// of lengths zlib rejects. A set with no codes, or a lone one-bit code, is accepted
    /// and its unused entries decode as `noSymbol`.
    private func build(
        _ table: UnsafeMutablePointer<UInt16>, from start: Int, count: Int, codeLengthCode: Bool
    ) -> Int? {
        var counts = [Int](repeating: 0, count: 16)
        for i in 0..<count { counts[Int(lengths[start + i])] += 1 }
        var longest = 15
        while longest >= 1 && counts[longest] == 0 { longest -= 1 }
        if longest == 0 {
            table[0] = UInt16(Self.noSymbol << 4 | 1)
            table[1] = table[0]
            return 1
        }
        var left = 1
        for len in 1...15 {
            left <<= 1
            left -= counts[len]
            if left < 0 { return nil }
        }
        if left > 0 && (codeLengthCode || longest != 1) { return nil }

        let size = 1 << longest
        table.update(repeating: UInt16(Self.noSymbol << 4 | longest), count: size)
        var next = [Int](repeating: 0, count: 16)
        var code = 0
        counts[0] = 0
        for len in 1...15 {
            code = (code + counts[len - 1]) << 1
            next[len] = code
        }
        for symbol in 0..<count {
            let len = Int(lengths[start + symbol])
            if len == 0 { continue }
            var forward = next[len]
            next[len] += 1
            var reversed = 0
            for _ in 0..<len {
                reversed = reversed << 1 | forward & 1
                forward >>= 1
            }
            let entry = UInt16(symbol << 4 | len)
            var index = reversed
            while index < size {
                table[index] = entry
                index += 1 << len
            }
        }
        return size - 1
    }

    private func useFixedTables() {
        for i in 0..<288 { lengths[i] = i < 144 ? 8 : (i < 256 ? 9 : (i < 280 ? 7 : 8)) }
        literalMask = build(literalTable, from: 0, count: 288, codeLengthCode: false) ?? 1
        for i in 0..<32 { lengths[i] = 5 }
        distanceMask = build(distanceTable, from: 0, count: 32, codeLengthCode: false) ?? 1
    }

    /// One `inflate` call with `space` bytes of output room. Sets `produced`.
    private func inflate(space: Int) -> Status {
        var left = space
        produced = 0
        while true {
            switch mode {
            case .head:
                if !need(16) { return .ok }
                let check = ((hold & 0xFF) << 8) + (hold >> 8)
                if check % 31 != 0 || hold & 0xF != 8 || (hold >> 4) & 0xF > 7 {
                    mode = .bad
                    continue
                }
                mode = hold & 0x2000 != 0 ? .dictionaryID : .type
                hold = 0
                bits = 0
            case .dictionaryID:
                if !need(32) { return .ok }
                hold = 0
                bits = 0
                mode = .dictionary
            case .dictionary:
                return .needDictionary
            case .type:
                if last {
                    drop(bits & 7)
                    mode = .check
                    continue
                }
                if !need(3) { return .ok }
                last = hold & 1 != 0
                let kind = (hold >> 1) & 3
                drop(3)
                switch kind {
                case 0:
                    mode = .stored
                case 1:
                    useFixedTables()
                    mode = .symbol
                case 2:
                    mode = .table
                default:
                    mode = .bad
                }
            case .stored:
                drop(bits & 7)
                if !need(32) { return .ok }
                if hold & 0xFFFF != (hold >> 16) ^ 0xFFFF {
                    mode = .bad
                    continue
                }
                length = Int(hold & 0xFFFF)
                hold = 0
                bits = 0
                mode = .copy
            case .copy:
                if length == 0 {
                    mode = .type
                    continue
                }
                let count = min(length, end - pos, left)
                if count == 0 { return .ok }
                for _ in 0..<count {
                    emit(input[pos])
                    pos += 1
                }
                left -= count
                length -= count
            case .table:
                if !need(14) { return .ok }
                literalCount = Int(hold & 31) + 257
                distanceCount = Int((hold >> 5) & 31) + 1
                lengthCodeCount = Int((hold >> 10) & 15) + 4
                drop(14)
                if literalCount > 286 || distanceCount > 30 {
                    mode = .bad
                    continue
                }
                have = 0
                mode = .lengthLengths
            case .lengthLengths:
                while have < lengthCodeCount {
                    if !need(3) { return .ok }
                    lengths[Self.lengthOrder[have]] = UInt8(hold & 7)
                    have += 1
                    drop(3)
                }
                while have < 19 {
                    lengths[Self.lengthOrder[have]] = 0
                    have += 1
                }
                guard let mask = build(codeTable, from: 0, count: 19, codeLengthCode: true) else {
                    mode = .bad
                    continue
                }
                codeMask = mask
                have = 0
                mode = .codeLengths
            case .codeLengths:
                var valid = true
                let wanted = literalCount + distanceCount
                while have < wanted {
                    guard let entry = peek(codeTable, codeMask) else { return .ok }
                    let width = entry & 15
                    let symbol = entry >> 4
                    if symbol < 16 || symbol == Self.noSymbol {
                        // An empty code length code reads every length as zero.
                        drop(width)
                        lengths[have] = symbol < 16 ? UInt8(symbol) : 0
                        have += 1
                        continue
                    }
                    var value: UInt8 = 0
                    var count = 0
                    if symbol == 16 {
                        if !need(width + 2) { return .ok }
                        drop(width)
                        if have == 0 {
                            valid = false
                            break
                        }
                        value = lengths[have - 1]
                        count = 3 + Int(hold & 3)
                        drop(2)
                    } else if symbol == 17 {
                        if !need(width + 3) { return .ok }
                        drop(width)
                        count = 3 + Int(hold & 7)
                        drop(3)
                    } else {
                        if !need(width + 7) { return .ok }
                        drop(width)
                        count = 11 + Int(hold & 127)
                        drop(7)
                    }
                    if have + count > wanted {
                        valid = false
                        break
                    }
                    for _ in 0..<count {
                        lengths[have] = value
                        have += 1
                    }
                }
                guard valid, lengths[256] != 0,
                    let literal = build(literalTable, from: 0, count: literalCount, codeLengthCode: false),
                    let distance = build(
                        distanceTable, from: literalCount, count: distanceCount, codeLengthCode: false)
                else {
                    mode = .bad
                    continue
                }
                literalMask = literal
                distanceMask = distance
                mode = .symbol
            case .symbol:
                guard let entry = peek(literalTable, literalMask) else { return .ok }
                drop(entry & 15)
                let symbol = entry >> 4
                if symbol < 256 {
                    length = symbol
                    mode = .literal
                } else if symbol == 256 {
                    mode = .type
                } else if symbol >= 286 {
                    mode = .bad
                } else {
                    length = Self.lengthBase[symbol - 257]
                    extra = Self.lengthExtra[symbol - 257]
                    mode = .lengthExtra
                }
            case .literal:
                if left == 0 { return .ok }
                emit(UInt8(truncatingIfNeeded: length))
                left -= 1
                mode = .symbol
            case .lengthExtra:
                if extra > 0 {
                    if !need(extra) { return .ok }
                    length += Int(hold & ((1 << UInt64(extra)) - 1))
                    drop(extra)
                }
                mode = .distance
            case .distance:
                guard let entry = peek(distanceTable, distanceMask) else { return .ok }
                drop(entry & 15)
                let symbol = entry >> 4
                if symbol >= 30 {
                    mode = .bad
                    continue
                }
                offset = Self.distanceBase[symbol]
                extra = Self.distanceExtra[symbol]
                mode = .distanceExtra
            case .distanceExtra:
                if extra > 0 {
                    if !need(extra) { return .ok }
                    offset += Int(hold & ((1 << UInt64(extra)) - 1))
                    drop(extra)
                }
                mode = .match
            case .match:
                if left == 0 { return .ok }
                if offset > total {
                    mode = .bad
                    continue
                }
                let count = min(length, left)
                for _ in 0..<count { emit(window[(total - offset) & (Self.windowSize - 1)]) }
                left -= count
                length -= count
                if length == 0 { mode = .symbol }
            case .check:
                if !need(32) { return .ok }
                let stored = UInt32(truncatingIfNeeded: hold).byteSwapped
                if stored != (adlerHigh % 65521) << 16 | (adlerLow % 65521) {
                    mode = .bad
                    continue
                }
                hold = 0
                bits = 0
                mode = .done
            case .done:
                return .streamEnd
            case .bad:
                return .dataError
            }
        }
    }
}
