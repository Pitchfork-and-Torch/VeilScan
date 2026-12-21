import Foundation

/// Text of a QR symbol from its corrected data codewords.
///
/// Two readers run over the same codewords. `referenceText` follows the OpenCV 5.1 decoder and
/// its Python binding step by step, so a symbol that the reference engine reads gives the
/// same string here. `standardText` is a plain ISO/IEC 18004 segment reader that also covers
/// what the reference cannot return as a Python string: kanji mode, byte data that is
/// not UTF-8 behind an ECI designator, and a byte segment after an ECI designator.
enum QRPayload {
    static let alphanumeric = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:".utf8)

    /// Reference text when there is one, the standard reading otherwise. Nil when neither reader
    /// accepts the bit stream or the text is empty.
    ///
    /// Numeric, alphanumeric, and byte payloads stay with the reference reader: when Python
    /// gets nothing for those, this returns nil as well. The standard reader runs only when
    /// the first segment is one the reference cannot turn into a Python string.
    static func text(data: [UInt8], version: Int) -> String? {
        if let text = referenceText(data: data, version: version) { return text }
        guard let first = data.first else { return nil }
        let mode = Int(first >> 4)
        if mode == 1 || mode == 2 || mode == 4 { return nil }
        return standardText(data: data, version: version)
    }

    // MARK: Reference reader

    private struct StreamEnd: Error {}

    /// Bit reader with the exact end-of-data behavior of the reference: a read that starts past
    /// the end fails, a read that runs out part way returns the bits it has.
    private struct ReferenceStream {
        var data: [UInt8]
        var index = 0
        var bitsLeft = 8

        var isEmpty: Bool { index >= data.count }

        mutating func next(_ count: Int) throws -> Int {
            if index >= data.count { throw StreamEnd() }
            var bits = count
            var value = 0
            while bits >= bitsLeft {
                if index >= data.count { throw StreamEnd() }
                value |= Int(data[index]) << (bits - bitsLeft)
                index += 1
                bits -= bitsLeft
                bitsLeft = 8
            }
            if bits > 0 && index < data.count {
                value |= Int(data[index]) >> (bitsLeft - bits)
                bitsLeft -= bits
                data[index] &= UInt8(255 >> (8 - bitsLeft))
            }
            return value
        }
    }

    private struct ReferenceState {
        var stream: ReferenceStream
        var version: Int
        var firstMode = 0
        var eci = 0
        var result = [UInt8]()
    }

    /// Port of `QRCodeDecoderImpl::decodeSymbols`. An ECI designator restarts the reader on the
    /// rest of the stream and clears the text read so far, and the outer loop then goes on
    /// reading after the inner terminator; both are kept because they decide what the reference
    /// returns for such symbols.
    private static func referenceSegments(_ state: inout ReferenceState) throws -> Bool {
        if state.stream.isEmpty { throw StreamEnd() }
        state.result.removeAll(keepingCapacity: true)
        while !state.stream.isEmpty {
            let mode = try state.stream.next(4)
            if state.firstMode == 0 { state.firstMode = mode }
            if mode == 0 || state.stream.isEmpty { return true }
            switch mode {
            case 1:
                let count = try state.stream.next(QRSpec.characterCountBits(mode: 1, version: state.version))
                for _ in 0..<count / 3 {
                    let triple = try state.stream.next(10)
                    // The reference emits non-digit characters for a group above 999.
                    // Such a stream is not a clean read, so it is refused here.
                    if triple > 999 { return false }
                    state.result.append(UInt8(48 + triple / 100))
                    state.result.append(UInt8(48 + triple / 10 % 10))
                    state.result.append(UInt8(48 + triple % 10))
                }
                let rest = count % 3
                if rest == 2 {
                    let pair = try state.stream.next(7)
                    if pair > 99 { return false }
                    state.result.append(UInt8(48 + pair / 10))
                    state.result.append(UInt8(48 + pair % 10))
                } else if rest == 1 {
                    let digit = try state.stream.next(4)
                    if digit > 9 { return false }
                    state.result.append(UInt8(48 + digit))
                }
            case 2:
                let count = try state.stream.next(QRSpec.characterCountBits(mode: 2, version: state.version))
                for _ in 0..<count / 2 {
                    let pair = try state.stream.next(11)
                    if pair >= 45 * 45 { return false }
                    state.result.append(alphanumeric[pair / 45])
                    state.result.append(alphanumeric[pair % 45])
                }
                if count % 2 == 1 {
                    let value = try state.stream.next(6)
                    if value >= 45 { return false }
                    state.result.append(alphanumeric[value])
                }
            case 4:
                let count = try state.stream.next(QRSpec.characterCountBits(mode: 4, version: state.version))
                for _ in 0..<count {
                    state.result.append(UInt8(try state.stream.next(8)))
                }
            case 7:
                var designator = try state.stream.next(8)
                for i in 0..<8 {
                    if designator & (1 << (7 - i)) == 0 { break }
                    designator |= try state.stream.next(8) << ((i + 1) * 8)
                }
                if state.eci == 0 { state.eci = designator }
                if try !referenceSegments(&state) { return false }
            case 8:
                let count = try state.stream.next(QRSpec.characterCountBits(mode: 8, version: state.version))
                for _ in 0..<count {
                    let value = try state.stream.next(13)
                    let high = value / 0xC0
                    var symbol = (high << 8) + (value - high * 0xC0)
                    if symbol <= 0x9FFC - 0x8140 {
                        symbol += 0x8140
                    } else if symbol >= 0xE040 - 0xC140 && symbol <= 0xEBBF - 0xC140 {
                        symbol += 0xC140
                    }
                    state.result.append(UInt8((symbol >> 8) & 0xFF))
                    state.result.append(UInt8(symbol & 0xFF))
                }
            case 3:
                // Structured append header: sequence number, total, parity.
                _ = try state.stream.next(4)
                _ = try state.stream.next(4)
                _ = try state.stream.next(8)
            default:
                return false
            }
        }
        return true
    }

    /// The loose UTF-8 test of the reference: lead byte and continuation bytes only.
    private static func looseUTF8(_ bytes: [UInt8]) -> Bool {
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if byte >= 0x80 {
                let length: Int
                if byte & 0xE0 == 0xC0 {
                    length = 2
                } else if byte & 0xF0 == 0xE0 {
                    length = 3
                } else if byte & 0xF8 == 0xF0 {
                    length = 4
                } else {
                    return false
                }
                for j in 1..<length {
                    if i + j >= bytes.count || bytes[i + j] & 0xC0 != 0x80 { return false }
                }
                i += length - 1
            }
            i += 1
        }
        return true
    }

    private static func isASCII(_ bytes: [UInt8]) -> Bool {
        for b in bytes where b >= 0x80 { return false }
        return true
    }

    /// What `cv2.QRCodeDetector().detectAndDecode` hands to Python for these data codewords.
    ///
    /// Nil where Python gets an empty string or an exception: a stream the reference refuses,
    /// bytes that are not strict UTF-8 after its own conversion, or text that starts with NUL
    /// (the binding stops at the first NUL byte).
    static func referenceText(data: [UInt8], version: Int) -> String? {
        var state = ReferenceState(stream: ReferenceStream(data: data), version: version)
        guard let parsed = try? referenceSegments(&state), parsed else { return nil }
        var bytes = state.result
        switch state.firstMode {
        case 1, 2:
            if !isASCII(bytes) { return nil }
        case 4:
            if state.eci == 26 {
                if !looseUTF8(bytes) { return nil }
            } else if state.eci == 25 {
                return nil
            } else if !isASCII(bytes) && !looseUTF8(bytes) {
                // One byte per character: Latin-1 written out as UTF-8.
                var wide = [UInt8]()
                wide.reserveCapacity(bytes.count * 2)
                for b in bytes {
                    if b >= 0x80 {
                        wide.append(0xC0 | (b >> 6))
                        wide.append(0x80 | (b & 0x3F))
                    } else {
                        wide.append(b)
                    }
                }
                bytes = wide
            }
        case 3, 7, 8:
            break
        default:
            return nil
        }
        if let end = bytes.firstIndex(of: 0) { bytes.removeSubrange(end...) }
        if bytes.isEmpty { return nil }
        return bytes.utf8String()
    }

    // MARK: Standard reader

    private struct BitReader {
        let data: [UInt8]
        var position = 0

        var remaining: Int { data.count * 8 - position }

        mutating func read(_ count: Int) -> Int? {
            if count > remaining { return nil }
            var value = 0
            for _ in 0..<count {
                value = (value << 1) | Int((data[position >> 3] >> UInt8(7 - (position & 7))) & 1)
                position += 1
            }
            return value
        }
    }

    private enum Piece {
        case ascii([UInt8])
        case bytes([UInt8], eci: Int?)
        case kanji([UInt8])
    }

    /// Segment-by-segment reading of the data codewords.
    ///
    /// Byte segments without an ECI designator are UTF-8 when all of them together are valid
    /// UTF-8 and Latin-1 otherwise. ECI 26 is UTF-8, ECI 20 is Shift JIS, ECI 25 is UTF-16BE;
    /// every other designator is read as Latin-1, which is exact for ECI 1 and 3 and an
    /// approximation for the other single-byte code pages. Structured append headers and FNC1
    /// indicators are skipped.
    static func standardText(data: [UInt8], version: Int) -> String? {
        var reader = BitReader(data: data)
        var pieces = [Piece]()
        var eci: Int?
        segments: while reader.remaining >= 4 {
            guard let mode = reader.read(4) else { return nil }
            switch mode {
            case 0:
                break segments
            case 1:
                guard let count = reader.read(QRSpec.characterCountBits(mode: 1, version: version)) else { return nil }
                var digits = [UInt8]()
                digits.reserveCapacity(count)
                var left = count
                while left > 0 {
                    let take = min(3, left)
                    guard let group = reader.read([0, 4, 7, 10][take]) else { return nil }
                    if group >= [0, 10, 100, 1000][take] { return nil }
                    if take == 3 { digits.append(UInt8(48 + group / 100)) }
                    if take >= 2 { digits.append(UInt8(48 + group / 10 % 10)) }
                    digits.append(UInt8(48 + group % 10))
                    left -= take
                }
                pieces.append(.ascii(digits))
            case 2:
                guard let count = reader.read(QRSpec.characterCountBits(mode: 2, version: version)) else { return nil }
                var chars = [UInt8]()
                chars.reserveCapacity(count)
                var left = count
                while left >= 2 {
                    guard let pair = reader.read(11), pair < 45 * 45 else { return nil }
                    chars.append(alphanumeric[pair / 45])
                    chars.append(alphanumeric[pair % 45])
                    left -= 2
                }
                if left == 1 {
                    guard let value = reader.read(6), value < 45 else { return nil }
                    chars.append(alphanumeric[value])
                }
                pieces.append(.ascii(chars))
            case 4:
                guard let count = reader.read(QRSpec.characterCountBits(mode: 4, version: version)) else { return nil }
                if count * 8 > reader.remaining { return nil }
                var bytes = [UInt8]()
                bytes.reserveCapacity(count)
                for _ in 0..<count { bytes.append(UInt8(reader.read(8) ?? 0)) }
                pieces.append(.bytes(bytes, eci: eci))
            case 8:
                guard let count = reader.read(QRSpec.characterCountBits(mode: 8, version: version)) else { return nil }
                if count * 13 > reader.remaining { return nil }
                var bytes = [UInt8]()
                bytes.reserveCapacity(count * 2)
                for _ in 0..<count {
                    let value = reader.read(13) ?? 0
                    var symbol = ((value / 0xC0) << 8) | (value % 0xC0)
                    symbol += symbol < 0x1F00 ? 0x8140 : 0xC140
                    bytes.append(UInt8((symbol >> 8) & 0xFF))
                    bytes.append(UInt8(symbol & 0xFF))
                }
                pieces.append(.kanji(bytes))
            case 7:
                guard let first = reader.read(8) else { return nil }
                if first & 0x80 == 0 {
                    eci = first
                } else if first & 0xC0 == 0x80 {
                    guard let low = reader.read(8) else { return nil }
                    eci = ((first & 0x3F) << 8) | low
                } else if first & 0xE0 == 0xC0 {
                    guard let low = reader.read(16) else { return nil }
                    eci = ((first & 0x1F) << 16) | low
                } else {
                    return nil
                }
            case 3:
                guard reader.read(16) != nil else { return nil }
            case 5:
                break
            case 9:
                guard reader.read(8) != nil else { return nil }
            default:
                return nil
            }
        }

        var plain = [UInt8]()
        for piece in pieces {
            if case .bytes(let bytes, eci: nil) = piece { plain.append(contentsOf: bytes) }
        }
        let plainIsUTF8 = plain.utf8String() != nil

        var text = ""
        var pending = [UInt8]()
        var pendingECI: Int?
        func flush() {
            if pending.isEmpty { return }
            switch pendingECI {
            case nil:
                text += plainIsUTF8 ? (pending.utf8String() ?? pending.latin1String()) : pending.latin1String()
            case 26:
                text += pending.utf8String() ?? pending.latin1String()
            case 20:
                text += QRShiftJIS.decode(pending)
            case 25:
                var units = [UInt16]()
                var i = 0
                while i + 1 < pending.count {
                    units.append(UInt16(pending[i]) << 8 | UInt16(pending[i + 1]))
                    i += 2
                }
                text += String(decoding: units, as: UTF16.self)
            default:
                text += pending.latin1String()
            }
            pending.removeAll(keepingCapacity: true)
        }
        for piece in pieces {
            switch piece {
            case .ascii(let bytes):
                flush()
                text += String(decoding: bytes, as: UTF8.self)
            case .bytes(let bytes, let pieceECI):
                // Adjacent byte segments in one character set are joined first, because an
                // encoder may split a multi-byte character across segments.
                if pieceECI != pendingECI { flush() }
                pendingECI = pieceECI
                pending.append(contentsOf: bytes)
            case .kanji(let bytes):
                flush()
                text += QRShiftJIS.decode(bytes)
            }
        }
        flush()
        return text.isEmpty ? nil : text
    }
}

/// Shift JIS to Unicode for kanji-mode segments and ECI 20 byte segments.
enum QRShiftJIS {
    /// On Apple platforms Foundation converts exactly. Elsewhere, and for input Foundation
    /// refuses, the conversion covers the parts of JIS X 0208 that follow a formula (ASCII,
    /// half-width katakana, full-width digits and Latin letters, hiragana, katakana, Greek,
    /// Cyrillic, and four common marks) and writes U+FFFD for every other character,
    /// which includes all kanji.
    static func decode(_ bytes: [UInt8]) -> String {
        #if canImport(Darwin)
        if let exact = String(data: Data(bytes), encoding: .shiftJIS) { return exact }
        #endif
        return approximate(bytes)
    }

    static func approximate(_ bytes: [UInt8]) -> String {
        var scalars = String.UnicodeScalarView()
        func append(_ value: Int) {
            scalars.append(Unicode.Scalar(UInt32(value)) ?? "\u{FFFD}")
        }
        var i = 0
        while i < bytes.count {
            let lead = Int(bytes[i])
            i += 1
            if lead < 0x80 {
                append(lead)
                continue
            }
            if lead >= 0xA1 && lead <= 0xDF {
                append(0xFF61 + lead - 0xA1)
                continue
            }
            let isLead = (lead >= 0x81 && lead <= 0x9F) || (lead >= 0xE0 && lead <= 0xFC)
            guard isLead, i < bytes.count else {
                append(0xFFFD)
                continue
            }
            let trail = Int(bytes[i])
            guard trail >= 0x40, trail <= 0xFC, trail != 0x7F else {
                append(0xFFFD)
                continue
            }
            i += 1
            var row = (lead - (lead < 0xA0 ? 0x81 : 0xC1)) * 2 + 1
            let cell: Int
            if trail >= 0x9F {
                row += 1
                cell = trail - 0x9E
            } else {
                cell = trail - 0x3F - (trail >= 0x80 ? 1 : 0)
            }
            append(unicode(row: row, cell: cell))
        }
        return String(scalars)
    }

    /// Code point for a JIS X 0208 row and cell (both from 1), U+FFFD outside the formula ranges.
    private static func unicode(row: Int, cell: Int) -> Int {
        switch row {
        case 1:
            switch cell {
            case 1: return 0x3000
            case 2: return 0x3001
            case 3: return 0x3002
            case 28: return 0x30FC
            default: return 0xFFFD
            }
        case 3:
            if cell >= 16 && cell <= 25 { return 0xFF10 + cell - 16 }
            if cell >= 33 && cell <= 58 { return 0xFF21 + cell - 33 }
            if cell >= 65 && cell <= 90 { return 0xFF41 + cell - 65 }
        case 4:
            if cell <= 83 { return 0x3041 + cell - 1 }
        case 5:
            if cell <= 86 { return 0x30A1 + cell - 1 }
        case 6:
            if cell <= 17 { return 0x0391 + cell - 1 }
            if cell <= 24 { return 0x03A3 + cell - 18 }
            if cell >= 33 && cell <= 49 { return 0x03B1 + cell - 33 }
            if cell >= 50 && cell <= 56 { return 0x03C3 + cell - 50 }
        case 7:
            if cell <= 6 { return 0x0410 + cell - 1 }
            if cell == 7 { return 0x0401 }
            if cell <= 33 { return 0x0416 + cell - 8 }
            if cell >= 49 && cell <= 54 { return 0x0430 + cell - 49 }
            if cell == 55 { return 0x0451 }
            if cell >= 56 && cell <= 81 { return 0x0436 + cell - 56 }
        default:
            break
        }
        return 0xFFFD
    }
}
