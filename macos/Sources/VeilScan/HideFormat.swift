import Foundation

#if canImport(Compression)
import Compression
#endif

#if canImport(CryptoKit)
import CryptoKit
#endif

struct HideError: LocalizedError, Sendable {
    var message: String

    var errorDescription: String? { message }

    static func fail(_ message: String) -> HideError {
        HideError(message: message)
    }
}

enum HideMethod: String, CaseIterable, Identifiable, Sendable {
    case lsb
    case pngChunk
    case trailer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lsb: return "Image LSB"
        case .pngChunk: return "PNG chunk"
        case .trailer: return "File trailer"
        }
    }

    var blurb: String {
        switch self {
        case .lsb:
            return "Lossless PNG. The message is written into the lowest pixel bits. The picture looks the same."
        case .pngChunk:
            return "Lossless PNG. The message is stored in a text chunk. The pixels stay unchanged."
        case .trailer:
            return "Any file. A short block with a magic header and a checksum is added at the end."
        }
    }
}

enum LsbMode: Sendable {
    case red
    case green
    case blue
    case rgb

    var label: String {
        switch self {
        case .red: return "red LSB"
        case .green: return "green LSB"
        case .blue: return "blue LSB"
        case .rgb: return "red, green, and blue LSB"
        }
    }
}

struct Raster: Sendable {
    var width: Int
    var height: Int
    var rgb: [UInt8]
}

struct SpatialMark: Sendable {
    var bits: Int
    var mode: LsbMode

    func covers(x: Int, y: Int, width: Int) -> Bool {
        let pixel = y * width + x
        switch mode {
        case .rgb:
            return pixel < (bits + 2) / 3
        case .red, .green, .blue:
            return pixel < bits
        }
    }
}

struct HiddenTrace: Sendable {
    var summary: String
    var text: String?
    var mark: SpatialMark?
}

struct HideRequest: Sendable {
    var file: Data
    var raster: Raster?
    var exactPNG: Bool
    var message: String
    var passphrase: String
    var method: HideMethod
}

struct BuiltHide: Sendable {
    var bytes: Data
    var note: String
    var sealed: Bool
}

enum HideFormat {
    static func capacityNote(method: HideMethod, raster: Raster?, isImage: Bool) -> String {
        switch method {
        case .trailer:
            return "Any file. The message is added at the end, with a magic header and a checksum."
        case .pngChunk:
            if !isImage {
                return "PNG chunk needs an image. File trailer works on this file."
            }
            return "Lossless PNG. The message is stored in a text chunk, so the pixels stay as they are."
        case .lsb:
            guard isImage, let raster else {
                return "Image LSB needs a picture. File trailer works on this file."
            }
            let red = max(0, raster.width * raster.height / 8 - 5)
            let all = max(0, raster.width * raster.height * 3 / 8 - 5)
            return "Lossless PNG. The red channel holds about \(red) bytes. All three channels hold about \(all) bytes."
        }
    }

    static func preflight(_ request: HideRequest) throws {
        if request.message.isEmpty {
            throw HideError.fail("Enter a message.")
        }
        if request.message.utf8.count > 262_144 {
            throw HideError.fail("The message is longer than 256 KB.")
        }
        switch request.method {
        case .trailer:
            if request.file.count > 512 * 1024 * 1024 {
                throw HideError.fail("This file is larger than 512 MB.")
            }
        case .pngChunk:
            if request.raster == nil && !request.exactPNG {
                throw HideError.fail("PNG chunk needs an image. File trailer works on any file.")
            }
        case .lsb:
            guard let raster = request.raster else {
                throw HideError.fail("Image LSB needs a picture. File trailer works on any file.")
            }
            let bits = try payloadBits(message: request.message, passphrase: request.passphrase)
            let cap = raster.width * raster.height * 3
            if bits > cap {
                throw HideError.fail(
                    "This image can hold \(cap / 8) bytes in its pixels. The message needs \((bits + 7) / 8) bytes."
                )
            }
        }
    }

    static func build(_ request: HideRequest) throws -> BuiltHide {
        try preflight(request)
        switch request.method {
        case .lsb:
            return try buildLSB(request)
        case .pngChunk:
            return try buildPNG(request)
        case .trailer:
            return try buildTrailer(request)
        }
    }

    static func readSaved(file: Data, passphrase: String, method: HideMethod) throws -> String {
        let bytes = [UInt8](file)
        switch method {
        case .lsb:
            let raster = try PngImage.raster(from: bytes)
            return try readLSB(raster, passphrase: passphrase)
        case .pngChunk:
            return try readPNG(bytes, passphrase: passphrase)
        case .trailer:
            return try readTrailer(bytes, passphrase: passphrase)
        }
    }

    static func trace(raster: Raster?, file: Data) -> HiddenTrace {
        let bytes = [UInt8](file)
        var notes: [String] = []
        var text: String?
        var mark: SpatialMark?
        if let raster, let hit = lsbTrace(raster) {
            mark = hit.mark
            text = hit.text
            notes.append(hit.note)
        }
        if let hit = pngTrace(bytes) {
            if text == nil { text = hit.text }
            notes.append(hit.note)
        }
        if let hit = trailerTrace(bytes) {
            if text == nil { text = hit.text }
            notes.append(hit.note)
        }
        if notes.isEmpty {
            notes.append("No hidden text found in LSB bits, a PNG comment, or a file trailer.")
        }
        return HiddenTrace(summary: notes.joined(separator: " "), text: text, mark: mark)
    }

    private static func payloadBits(message: String, passphrase: String) throws -> Int {
        if passphrase.isEmpty {
            return (message.utf8.count + 5) * 8
        }
        let env = try ParsedEnvelope.make(message: message, passphrase: passphrase)
        return env.encoded().count * 8
    }

    private static func buildLSB(_ request: HideRequest) throws -> BuiltHide {
        guard var raster = request.raster else {
            throw HideError.fail("Image LSB needs a picture.")
        }
        let payload: [UInt8]
        if request.passphrase.isEmpty {
            let body = [UInt8](request.message.utf8)
            payload = body + [0] + be32(ByteHash.crc32(body))
        } else {
            payload = try ParsedEnvelope.make(message: request.message, passphrase: request.passphrase).encoded()
        }
        let bits = payload.count * 8
        let mode: LsbMode = bits <= raster.width * raster.height ? .red : .rgb
        guard let written = raster.writing(payload, mode: mode) else {
            throw HideError.fail("The message does not fit in this image.")
        }
        raster = written
        let png = try PngImage.encode(raster)
        var note = mode == .red
            ? "Lossless PNG. The message is in the red channel's lowest bit."
            : "Lossless PNG. The message uses the lowest red, green, and blue bits because it does not fit in red alone."
        if request.exactPNG {
            note += " Pixel values were taken from the PNG, then saved again."
        } else {
            note += " The picture was rasterized once before those bits were written."
        }
        if !request.passphrase.isEmpty {
            note += " Sealed with a passphrase."
        }
        return BuiltHide(bytes: Data(png), note: note, sealed: !request.passphrase.isEmpty)
    }

    private static func buildPNG(_ request: HideRequest) throws -> BuiltHide {
        let text: String
        if request.passphrase.isEmpty {
            text = request.message
        } else {
            let env = try ParsedEnvelope.make(message: request.message, passphrase: request.passphrase)
            text = marker + Data(env.encoded()).base64EncodedString()
        }
        let fileBytes = [UInt8](request.file)
        if request.exactPNG, let inserted = try? PngImage.insertComment(fileBytes, text: text) {
            var note = "The PNG pixels are unchanged. The message is in a text chunk."
            if !request.passphrase.isEmpty {
                note += " Sealed with a passphrase."
            }
            return BuiltHide(bytes: Data(inserted), note: note, sealed: !request.passphrase.isEmpty)
        }
        guard let raster = request.raster else {
            throw HideError.fail("PNG chunk needs an image. File trailer works on any file.")
        }
        let fresh = try PngImage.encode(raster)
        let inserted = try PngImage.insertComment(fresh, text: text)
        var note = "Saved as a new PNG with the message in a text chunk."
        if !request.passphrase.isEmpty {
            note += " Sealed with a passphrase."
        }
        return BuiltHide(bytes: Data(inserted), note: note, sealed: !request.passphrase.isEmpty)
    }

    private static func buildTrailer(_ request: HideRequest) throws -> BuiltHide {
        let env = try ParsedEnvelope.make(message: request.message, passphrase: request.passphrase)
        let out = Trailer.append([UInt8](request.file), envelope: env.encoded())
        var note = "The original bytes stay in place. A block with a magic header and a checksum was added at the end."
        if !request.passphrase.isEmpty {
            note += " Sealed with a passphrase."
        }
        return BuiltHide(bytes: Data(out), note: note, sealed: !request.passphrase.isEmpty)
    }

    private static func readLSB(_ raster: Raster, passphrase: String) throws -> String {
        if passphrase.isEmpty {
            if let text = nulText(raster, mode: .red, printable: false) { return text }
            if let text = nulText(raster, mode: .rgb, printable: false) { return text }
            if let env = readEnvelope(raster, mode: .red), !env.sealed {
                return try env.text(passphrase: "")
            }
            if let env = readEnvelope(raster, mode: .rgb), !env.sealed {
                return try env.text(passphrase: "")
            }
            if readEnvelope(raster, mode: .red)?.sealed == true || readEnvelope(raster, mode: .rgb)?.sealed == true {
                throw HideError.fail("This message needs a passphrase.")
            }
            throw HideError.fail("No LSB message was found in this image.")
        }
        if let env = readEnvelope(raster, mode: .red), env.sealed {
            return try env.text(passphrase: passphrase)
        }
        if let env = readEnvelope(raster, mode: .rgb), env.sealed {
            return try env.text(passphrase: passphrase)
        }
        if nulText(raster, mode: .red, printable: false) != nil || nulText(raster, mode: .rgb, printable: false) != nil {
            throw HideError.fail("This message is not sealed. Leave the passphrase blank.")
        }
        throw HideError.fail("The passphrase did not open an LSB message in this image.")
    }

    private static func readPNG(_ bytes: [UInt8], passphrase: String) throws -> String {
        let items = PngImage.texts(bytes).filter { keepKey($0.keyword) }
        if items.isEmpty {
            throw HideError.fail("No message chunk was found in this PNG.")
        }
        var sawSealed = false
        var sawPlain = false
        var plain: String?
        for item in items {
            if let env = ParsedEnvelope.fromMarker(item.text) {
                if env.sealed {
                    sawSealed = true
                    if !passphrase.isEmpty {
                        return try env.text(passphrase: passphrase)
                    }
                } else if passphrase.isEmpty {
                    return try env.text(passphrase: "")
                } else {
                    sawPlain = true
                }
            } else if item.keyword.compare("Comment", options: .caseInsensitive) == .orderedSame, plain == nil {
                plain = item.text
                sawPlain = true
            }
        }
        if passphrase.isEmpty {
            if let plain { return plain }
            if sawSealed { throw HideError.fail("This message needs a passphrase.") }
        } else if sawSealed {
            throw HideError.fail("The passphrase did not open this message.")
        } else if sawPlain {
            throw HideError.fail("This message is not sealed. Leave the passphrase blank.")
        }
        throw HideError.fail("No message chunk was found in this PNG.")
    }

    private static func readTrailer(_ bytes: [UInt8], passphrase: String) throws -> String {
        guard let raw = Trailer.extract(bytes), let env = ParsedEnvelope.parse(raw), env.totalBytes == raw.count else {
            throw HideError.fail("No VeilScan trailer was found, or the checksum did not match.")
        }
        return try env.text(passphrase: passphrase)
    }

    private struct Hit {
        var note: String
        var text: String?
        var mark: SpatialMark?
    }

    private static func lsbTrace(_ raster: Raster) -> Hit? {
        let modes: [LsbMode] = [.red, .rgb, .green, .blue]
        for mode in modes {
            if let text = nulText(raster, mode: mode, printable: true) {
                let bytes = text.utf8.count + 5
                return Hit(
                    note: "Hidden text in the \(mode.label), \(text.utf8.count) bytes.",
                    text: text,
                    mark: SpatialMark(bits: bytes * 8, mode: mode)
                )
            }
        }
        for mode in [LsbMode.red, .rgb] {
            guard let env = readEnvelope(raster, mode: mode) else { continue }
            let bits = env.totalBytes * 8
            if env.sealed {
                return Hit(
                    note: "Sealed payload in the \(mode.label), \(env.body.count) bytes.",
                    text: nil,
                    mark: SpatialMark(bits: bits, mode: mode)
                )
            }
            if let text = try? env.text(passphrase: ""), isPrintable(text) {
                return Hit(
                    note: "Hidden text in the \(mode.label), \(text.utf8.count) bytes.",
                    text: text,
                    mark: SpatialMark(bits: bits, mode: mode)
                )
            }
        }
        return nil
    }

    private static func pngTrace(_ bytes: [UInt8]) -> Hit? {
        let items = PngImage.texts(bytes).filter { keepKey($0.keyword) }
        for item in items {
            if let env = ParsedEnvelope.fromMarker(item.text) {
                if env.sealed {
                    return Hit(note: "PNG comment chunk holds a sealed payload. It is not painted on the pixels.", text: nil, mark: nil)
                }
                if let text = try? env.text(passphrase: ""), !text.isEmpty {
                    return Hit(note: "PNG comment chunk holds text outside the pixels.", text: text, mark: nil)
                }
            }
        }
        if let item = items.first(where: { $0.keyword.compare("Comment", options: .caseInsensitive) == .orderedSame }),
           !item.text.isEmpty {
            return Hit(note: "PNG comment chunk holds text outside the pixels.", text: item.text, mark: nil)
        }
        return nil
    }

    private static func trailerTrace(_ bytes: [UInt8]) -> Hit? {
        guard let raw = Trailer.extract(bytes), let env = ParsedEnvelope.parse(raw), env.totalBytes == raw.count else {
            return nil
        }
        if env.sealed {
            return Hit(note: "File trailer holds a sealed payload.", text: nil, mark: nil)
        }
        if let text = try? env.text(passphrase: ""), !text.isEmpty {
            return Hit(note: "File trailer holds text.", text: text, mark: nil)
        }
        return nil
    }

    private static func nulText(_ raster: Raster, mode: LsbMode, printable: Bool) -> String? {
        var walk = BitWalk(raster: raster, mode: mode)
        var body: [UInt8] = []
        var sawNul = false
        while body.count < 262_144 {
            guard let byte = walk.readByte() else { return nil }
            if byte == 0 {
                sawNul = true
                break
            }
            body.append(byte)
        }
        guard sawNul, !body.isEmpty else { return nil }
        guard let crcBytes = walk.read(4), crcBytes.count == 4 else { return nil }
        let crc = readBE32(crcBytes, 0)
        guard crc == ByteHash.crc32(body) else { return nil }
        guard let text = String(bytes: body, encoding: .utf8) else { return nil }
        if printable && !isPrintable(text) { return nil }
        return text
    }

    private static func readEnvelope(_ raster: Raster, mode: LsbMode) -> ParsedEnvelope? {
        var walk = BitWalk(raster: raster, mode: mode)
        guard let header = walk.read(26), header.count == 26 else { return nil }
        guard header.starts(with: markerBytes) else { return nil }
        guard header[4] == 1 else { return nil }
        let len = Int(readBE32(header, 22))
        guard len <= 1_048_576 else { return nil }
        guard let rest = walk.read(len + 4), rest.count == len + 4 else { return nil }
        return ParsedEnvelope.parse(header + rest)
    }
}

struct BitWalk {
    var rgb: [UInt8]
    var width: Int
    var height: Int
    var mode: LsbMode
    var cursor = 0

    init(raster: Raster, mode: LsbMode) {
        rgb = raster.rgb
        width = raster.width
        height = raster.height
        self.mode = mode
    }

    var capacity: Int {
        switch mode {
        case .rgb: return width * height * 3
        case .red, .green, .blue: return width * height
        }
    }

    mutating func write(_ payload: [UInt8]) -> Bool {
        guard payload.count * 8 <= capacity else { return false }
        for byte in payload {
            guard writeByte(byte) else { return false }
        }
        return true
    }

    mutating func writeByte(_ value: UInt8) -> Bool {
        for shift in stride(from: 7, through: 0, by: -1) {
            guard let index = offset(for: cursor) else { return false }
            let bit = (value >> shift) & 1
            rgb[index] = (rgb[index] & 0xFE) | bit
            cursor += 1
        }
        return true
    }

    mutating func read(_ count: Int) -> [UInt8]? {
        var out: [UInt8] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            guard let byte = readByte() else { return nil }
            out.append(byte)
        }
        return out
    }

    mutating func readByte() -> UInt8? {
        var value: UInt8 = 0
        for shift in stride(from: 7, through: 0, by: -1) {
            guard let index = offset(for: cursor) else { return nil }
            let bit = rgb[index] & 1
            value |= bit << shift
            cursor += 1
        }
        return value
    }

    private func offset(for bit: Int) -> Int? {
        guard bit >= 0, bit < capacity else { return nil }
        switch mode {
        case .red: return bit * 3
        case .green: return bit * 3 + 1
        case .blue: return bit * 3 + 2
        case .rgb: return bit
        }
    }
}

extension Raster {
    func writing(_ payload: [UInt8], mode: LsbMode) -> Raster? {
        var walk = BitWalk(raster: self, mode: mode)
        guard walk.write(payload) else { return nil }
        var copy = self
        copy.rgb = walk.rgb
        return copy
    }
}

enum ByteHash {
    static func crc32(_ bytes: some Sequence<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            let index = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = table[index] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        for byte in bytes {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        return (b << 16) | a
    }

    private static let table: [UInt32] = (0..<256).map { entry in
        var crc = UInt32(entry)
        for _ in 0..<8 {
            if crc & 1 == 1 {
                crc = 0xEDB8_8320 ^ (crc >> 1)
            } else {
                crc >>= 1
            }
        }
        return crc
    }
}

enum StoredZlib {
    static func compress(_ raw: [UInt8]) -> [UInt8] {
        #if canImport(Compression)
        if let apple = compressApple(raw),
           let back = decompress(apple, maxOut: max(raw.count, 1)),
           back == raw {
            return apple
        }
        #endif
        return compressStored(raw)
    }

    static func decompress(_ data: [UInt8], maxOut: Int) -> [UInt8]? {
        if let stored = decompressStored(data), stored.count <= maxOut {
            return stored
        }
        #if canImport(Compression)
        if let apple = decompressApple(data, maxOut: maxOut) {
            return apple
        }
        #endif
        return nil
    }

    static func compressStored(_ raw: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0x78, 0x01]
        if raw.isEmpty {
            out.append(0x01)
            out.append(contentsOf: [0x00, 0x00, 0xFF, 0xFF])
        } else {
            var offset = 0
            while offset < raw.count {
                let count = min(65535, raw.count - offset)
                let final = offset + count == raw.count
                out.append(final ? 0x01 : 0x00)
                let len = UInt16(count)
                let nlen = ~len
                out.append(UInt8(len & 0xFF))
                out.append(UInt8(len >> 8))
                out.append(UInt8(nlen & 0xFF))
                out.append(UInt8(nlen >> 8))
                out.append(contentsOf: raw[offset..<(offset + count)])
                offset += count
            }
        }
        out.append(contentsOf: be32(ByteHash.adler32(raw)))
        return out
    }

    static func decompressStored(_ data: [UInt8]) -> [UInt8]? {
        guard data.count >= 6 else { return nil }
        let cmf = Int(data[0])
        let flg = Int(data[1])
        guard cmf & 0x0F == 8 else { return nil }
        guard (cmf * 256 + flg) % 31 == 0 else { return nil }
        guard flg & 0x20 == 0 else { return nil }
        var index = 2
        var out: [UInt8] = []
        var final = false
        while !final {
            guard index < data.count else { return nil }
            let header = data[index]
            index += 1
            final = header & 1 == 1
            let kind = (header >> 1) & 0x03
            guard kind == 0 else { return nil }
            guard index + 4 <= data.count else { return nil }
            let len = Int(data[index]) | (Int(data[index + 1]) << 8)
            let nlen = Int(data[index + 2]) | (Int(data[index + 3]) << 8)
            index += 4
            guard nlen == (len ^ 0xFFFF) else { return nil }
            guard index + len <= data.count else { return nil }
            out.append(contentsOf: data[index..<(index + len)])
            index += len
            if out.count > 80_000_000 { return nil }
        }
        guard index + 4 <= data.count else { return nil }
        let sum = readBE32(data, index)
        index += 4
        guard index == data.count else { return nil }
        guard ByteHash.adler32(out) == sum else { return nil }
        return out
    }

    #if canImport(Compression)
    private static func compressApple(_ raw: [UInt8]) -> [UInt8]? {
        if raw.isEmpty { return nil }
        let cap = raw.count + raw.count / 8 + 128
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
        defer { dst.deallocate() }
        let written = raw.withUnsafeBufferPointer { source -> Int in
            guard let base = source.baseAddress else { return 0 }
            return compression_encode_buffer(dst, cap, base, raw.count, nil, COMPRESSION_ZLIB)
        }
        guard written > 0 else { return nil }
        return Array(UnsafeBufferPointer(start: dst, count: written))
    }

    private static func decompressApple(_ data: [UInt8], maxOut: Int) -> [UInt8]? {
        guard maxOut > 0, !data.isEmpty else { return nil }
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: maxOut)
        defer { dst.deallocate() }
        let written = data.withUnsafeBytes { source -> Int in
            guard let base = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(dst, maxOut, base, data.count, nil, COMPRESSION_ZLIB)
        }
        guard written > 0 else { return nil }
        return Array(UnsafeBufferPointer(start: dst, count: written))
    }
    #endif
}

struct ParsedEnvelope: Sendable {
    var sealed: Bool
    var salt: [UInt8]
    var body: [UInt8]
    var totalBytes: Int

    static func make(message: String, passphrase: String) throws -> ParsedEnvelope {
        if passphrase.isEmpty {
            let body = [UInt8](message.utf8)
            let draft = ParsedEnvelope(sealed: false, salt: [UInt8](repeating: 0, count: 16), body: body, totalBytes: 0)
            return ParsedEnvelope(sealed: false, salt: draft.salt, body: body, totalBytes: draft.encoded().count)
        }
        let sealed = try HideSeal.seal([UInt8](message.utf8), passphrase: passphrase)
        let draft = ParsedEnvelope(sealed: true, salt: sealed.salt, body: sealed.combined, totalBytes: 0)
        return ParsedEnvelope(sealed: true, salt: sealed.salt, body: sealed.combined, totalBytes: draft.encoded().count)
    }

    func encoded() -> [UInt8] {
        var salt16 = [UInt8](salt.prefix(16))
        if salt16.count < 16 {
            salt16.append(contentsOf: [UInt8](repeating: 0, count: 16 - salt16.count))
        }
        var out = markerBytes
        out.append(1)
        out.append(sealed ? 1 : 0)
        out.append(contentsOf: salt16)
        out.append(contentsOf: be32(UInt32(body.count)))
        out.append(contentsOf: body)
        let crc = ByteHash.crc32(out[4...])
        out.append(contentsOf: be32(crc))
        return out
    }

    static func parse(_ bytes: [UInt8], offset: Int = 0) -> ParsedEnvelope? {
        guard bytes.count >= offset + 30 else { return nil }
        guard Array(bytes[offset..<(offset + 4)]) == markerBytes else { return nil }
        guard bytes[offset + 4] == 1 else { return nil }
        let flags = bytes[offset + 5]
        guard flags & ~UInt8(1) == 0 else { return nil }
        let len = Int(readBE32(bytes, offset + 22))
        guard len <= 1_048_576 else { return nil }
        let total = 26 + len + 4
        guard bytes.count >= offset + total else { return nil }
        let bodyStart = offset + 26
        let body = Array(bytes[bodyStart..<(bodyStart + len)])
        let crc = readBE32(bytes, bodyStart + len)
        let covered = bytes[(offset + 4)..<(bodyStart + len)]
        guard ByteHash.crc32(covered) == crc else { return nil }
        let salt = Array(bytes[(offset + 6)..<(offset + 22)])
        return ParsedEnvelope(sealed: flags & 1 == 1, salt: salt, body: body, totalBytes: total)
    }

    static func fromMarker(_ text: String) -> ParsedEnvelope? {
        guard text.hasPrefix(marker) else { return nil }
        let encoded = String(text.dropFirst(marker.count))
        guard let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else { return nil }
        let bytes = [UInt8](data)
        guard let env = parse(bytes), env.totalBytes == bytes.count else { return nil }
        return env
    }

    func text(passphrase: String) throws -> String {
        let clear: [UInt8]
        if sealed {
            if passphrase.isEmpty {
                throw HideError.fail("This message needs a passphrase.")
            }
            clear = try HideSeal.open(combined: body, salt: salt, passphrase: passphrase)
        } else {
            if !passphrase.isEmpty {
                throw HideError.fail("This message is not sealed. Leave the passphrase blank.")
            }
            clear = body
        }
        guard let value = String(bytes: clear, encoding: .utf8) else {
            throw HideError.fail("The hidden bytes are not UTF-8 text.")
        }
        return value
    }
}

enum HideSeal {
    static func seal(_ message: [UInt8], passphrase: String) throws -> (salt: [UInt8], combined: [UInt8]) {
        #if canImport(CryptoKit)
        let saltKey = SymmetricKey(size: .bits128)
        let salt = saltKey.withUnsafeBytes { Array($0) }
        let key = derivedKey(passphrase: passphrase, salt: salt)
        let box = try AES.GCM.seal(Data(message), using: key)
        guard let combined = box.combined else {
            throw HideError.fail("Could not seal the message.")
        }
        return (salt, [UInt8](combined))
        #else
        _ = message
        _ = passphrase
        throw HideError.fail("Sealing a passphrase needs CryptoKit.")
        #endif
    }

    static func open(combined: [UInt8], salt: [UInt8], passphrase: String) throws -> [UInt8] {
        #if canImport(CryptoKit)
        guard salt.count == 16, combined.count >= 28 else {
            throw HideError.fail("The passphrase did not open this message.")
        }
        let key = derivedKey(passphrase: passphrase, salt: salt)
        do {
            let box = try AES.GCM.SealedBox(combined: Data(combined))
            return [UInt8](try AES.GCM.open(box, using: key))
        } catch {
            throw HideError.fail("The passphrase did not open this message.")
        }
        #else
        _ = combined
        _ = salt
        _ = passphrase
        throw HideError.fail("Sealing a passphrase needs CryptoKit.")
        #endif
    }

    #if canImport(CryptoKit)
    private static func derivedKey(passphrase: String, salt: [UInt8]) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(passphrase.utf8)),
            salt: Data(salt),
            info: Data("VeilScan Hide v1".utf8),
            outputByteCount: 32
        )
    }
    #endif
}

enum Trailer {
    static let magic = [UInt8]("VSLEND1".utf8)
    static let footer = 15

    static func extract(_ file: [UInt8]) -> [UInt8]? {
        guard file.count >= footer + 30 else { return nil }
        let magicStart = file.count - footer
        guard Array(file[magicStart..<(magicStart + 7)]) == magic else { return nil }
        let len = Int(readBE32(file, magicStart + 7))
        let crc = readBE32(file, magicStart + 11)
        guard len <= 1_048_576 else { return nil }
        let start = magicStart - len
        guard start >= 0 else { return nil }
        let env = Array(file[start..<magicStart])
        guard ByteHash.crc32(env) == crc else { return nil }
        return env
    }

    static func append(_ file: [UInt8], envelope: [UInt8]) -> [UInt8] {
        var base = file
        if let old = extract(file) {
            let drop = old.count + footer
            if drop <= base.count {
                base.removeLast(drop)
            }
        }
        var out = base
        out.append(contentsOf: envelope)
        out.append(contentsOf: magic)
        out.append(contentsOf: be32(UInt32(envelope.count)))
        out.append(contentsOf: be32(ByteHash.crc32(envelope)))
        return out
    }
}

struct PngText {
    var keyword: String
    var text: String
}

enum PngImage {
    static let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]

    struct Chunk {
        var type: [UInt8]
        var data: [UInt8]
        var raw: [UInt8]
    }

    static func encode(_ raster: Raster) throws -> [UInt8] {
        guard raster.width > 0, raster.height > 0, raster.rgb.count == raster.width * raster.height * 3 else {
            throw HideError.fail("The image pixels are incomplete.")
        }
        guard raster.width <= 20_000, raster.height <= 20_000, raster.width * raster.height <= 40_000_000 else {
            throw HideError.fail("This image is too large.")
        }
        var raw: [UInt8] = []
        let row = raster.width * 3
        raw.reserveCapacity(raster.height * (1 + row))
        for y in 0..<raster.height {
            raw.append(0)
            let start = y * row
            raw.append(contentsOf: raster.rgb[start..<(start + row)])
        }
        let zlib = StoredZlib.compress(raw)
        var ihdr = be32(UInt32(raster.width))
        ihdr.append(contentsOf: be32(UInt32(raster.height)))
        ihdr.append(contentsOf: [8, 2, 0, 0, 0])
        var out = signature
        out.append(contentsOf: chunk("IHDR", ihdr))
        out.append(contentsOf: chunk("IDAT", zlib))
        out.append(contentsOf: chunk("IEND", []))
        return out
    }

    static func raster(from bytes: [UInt8]) throws -> Raster {
        guard bytes.starts(with: signature) else {
            throw HideError.fail("This is not a PNG.")
        }
        let parts = try chunks(bytes)
        guard let ihdr = parts.chunks.first(where: { ascii($0.type) == "IHDR" }), ihdr.data.count >= 13 else {
            throw HideError.fail("This PNG has no image header.")
        }
        let width = Int(readBE32(ihdr.data, 0))
        let height = Int(readBE32(ihdr.data, 4))
        let depth = ihdr.data[8]
        let color = ihdr.data[9]
        guard depth == 8 else {
            throw HideError.fail("Only 8-bit PNG images can keep exact pixels.")
        }
        guard ihdr.data[10] == 0, ihdr.data[11] == 0 else {
            throw HideError.fail("This PNG compression is not supported.")
        }
        guard ihdr.data[12] == 0 else {
            throw HideError.fail("Interlaced PNG images are rasterized instead.")
        }
        let channels: Int
        switch color {
        case 0: channels = 1
        case 2: channels = 3
        case 4: channels = 2
        case 6: channels = 4
        default:
            throw HideError.fail("This PNG color type is rasterized instead.")
        }
        guard width > 0, height > 0, width <= 20_000, height <= 20_000 else {
            throw HideError.fail("This image is too large.")
        }
        guard height <= 40_000_000 / width else {
            throw HideError.fail("This image is too large.")
        }
        var idat: [UInt8] = []
        for part in parts.chunks where ascii(part.type) == "IDAT" {
            idat.append(contentsOf: part.data)
        }
        let expected = height * (1 + width * channels)
        guard expected > 0, let inflated = StoredZlib.decompress(idat, maxOut: expected), inflated.count == expected else {
            throw HideError.fail("Could not read the PNG image data.")
        }
        let rgb = try unfilter(inflated, width: width, height: height, channels: channels)
        return Raster(width: width, height: height, rgb: rgb)
    }

    static func insertComment(_ bytes: [UInt8], text: String) throws -> [UInt8] {
        let parts = try chunks(bytes)
        let comment = chunk("iTXt", itxtData("Comment", text))
        var out = signature
        var placed = false
        for part in parts.chunks {
            let type = ascii(part.type)
            if type == "tEXt" || type == "iTXt" || type == "zTXt" {
                if let key = keyword(type: type, data: part.data), shouldReplace(key) {
                    continue
                }
            }
            if type == "IEND" {
                out.append(contentsOf: comment)
                placed = true
            }
            out.append(contentsOf: part.raw)
        }
        guard placed else {
            throw HideError.fail("This PNG has no end chunk.")
        }
        out.append(contentsOf: parts.trailing)
        return out
    }

    static func texts(_ bytes: [UInt8]) -> [PngText] {
        guard bytes.starts(with: signature), let parts = try? chunks(bytes) else { return [] }
        var out: [PngText] = []
        for part in parts.chunks {
            let type = ascii(part.type)
            if type == "tEXt", let item = parseText(part.data) {
                out.append(item)
            } else if type == "zTXt", let item = parseZtxt(part.data) {
                out.append(item)
            } else if type == "iTXt", let item = parseItxt(part.data) {
                out.append(item)
            }
        }
        return out
    }

    static func chunks(_ bytes: [UInt8]) throws -> (chunks: [Chunk], trailing: [UInt8]) {
        guard bytes.count >= 8, Array(bytes[0..<8]) == signature else {
            throw HideError.fail("This is not a PNG.")
        }
        var index = 8
        var list: [Chunk] = []
        while index + 12 <= bytes.count {
            let len = Int(readBE32(bytes, index))
            guard len >= 0, len < (1 << 28) else {
                throw HideError.fail("This PNG has a chunk the reader cannot accept.")
            }
            guard index + 12 + len <= bytes.count else {
                throw HideError.fail("This PNG ended inside a chunk.")
            }
            let type = Array(bytes[(index + 4)..<(index + 8)])
            let data = Array(bytes[(index + 8)..<(index + 8 + len)])
            let crc = readBE32(bytes, index + 8 + len)
            var covered = type
            covered.append(contentsOf: data)
            guard ByteHash.crc32(covered) == crc else {
                throw HideError.fail("A PNG chunk failed its checksum.")
            }
            let raw = Array(bytes[index..<(index + 12 + len)])
            list.append(Chunk(type: type, data: data, raw: raw))
            index += 12 + len
            if ascii(type) == "IEND" {
                return (list, Array(bytes[index...]))
            }
        }
        throw HideError.fail("This PNG has no end chunk.")
    }

    static func unfilter(_ data: [UInt8], width: Int, height: Int, channels: Int) throws -> [UInt8] {
        let rowBytes = width * channels
        var prior = [UInt8](repeating: 0, count: rowBytes)
        var out: [UInt8] = []
        out.reserveCapacity(height * width * 3)
        var index = 0
        for _ in 0..<height {
            guard index < data.count else {
                throw HideError.fail("The PNG image data is short.")
            }
            let filter = data[index]
            index += 1
            guard index + rowBytes <= data.count else {
                throw HideError.fail("The PNG image data is short.")
            }
            let source = Array(data[index..<(index + rowBytes)])
            index += rowBytes
            var recon = [UInt8](repeating: 0, count: rowBytes)
            for x in 0..<rowBytes {
                let raw = Int(source[x])
                let left = x >= channels ? Int(recon[x - channels]) : 0
                let up = Int(prior[x])
                let upLeft = x >= channels ? Int(prior[x - channels]) : 0
                let value: Int
                switch filter {
                case 0: value = raw
                case 1: value = raw + left
                case 2: value = raw + up
                case 3: value = raw + (left + up) / 2
                case 4: value = raw + paeth(left, up, upLeft)
                default:
                    throw HideError.fail("The PNG uses an unknown row filter.")
                }
                recon[x] = UInt8(truncatingIfNeeded: value)
            }
            prior = recon
            switch channels {
            case 1:
                for pixel in recon {
                    out.append(pixel)
                    out.append(pixel)
                    out.append(pixel)
                }
            case 2:
                var x = 0
                while x + 1 < recon.count {
                    let gray = recon[x]
                    out.append(gray)
                    out.append(gray)
                    out.append(gray)
                    x += 2
                }
            case 3:
                out.append(contentsOf: recon)
            case 4:
                var x = 0
                while x + 3 < recon.count {
                    out.append(recon[x])
                    out.append(recon[x + 1])
                    out.append(recon[x + 2])
                    x += 4
                }
            default:
                throw HideError.fail("This PNG color type is rasterized instead.")
            }
        }
        return out
    }

    private static func paeth(_ left: Int, _ up: Int, _ upLeft: Int) -> Int {
        let estimate = left + up - upLeft
        let dl = abs(estimate - left)
        let du = abs(estimate - up)
        let dul = abs(estimate - upLeft)
        if dl <= du && dl <= dul { return left }
        if du <= dul { return up }
        return upLeft
    }

    static func chunk(_ type: String, _ data: [UInt8]) -> [UInt8] {
        var covered = [UInt8](type.utf8)
        covered.append(contentsOf: data)
        var out = be32(UInt32(data.count))
        out.append(contentsOf: covered)
        out.append(contentsOf: be32(ByteHash.crc32(covered)))
        return out
    }

    private static func itxtData(_ keyword: String, _ text: String) -> [UInt8] {
        var data = [UInt8](keyword.utf8)
        data.append(0)
        data.append(0)
        data.append(0)
        data.append(0)
        data.append(0)
        data.append(contentsOf: [UInt8](text.utf8))
        return data
    }

    private static func parseText(_ data: [UInt8]) -> PngText? {
        guard let keyEnd = data.firstIndex(of: 0), keyEnd > 0 else { return nil }
        let keyword = latin1(Array(data[..<keyEnd]))
        let text = latin1(Array(data[(keyEnd + 1)...]))
        guard !keyword.isEmpty else { return nil }
        return PngText(keyword: keyword, text: text)
    }

    private static func parseZtxt(_ data: [UInt8]) -> PngText? {
        guard let keyEnd = data.firstIndex(of: 0), keyEnd > 0, keyEnd + 1 < data.count else { return nil }
        guard data[keyEnd + 1] == 0 else { return nil }
        let payload = Array(data[(keyEnd + 2)...])
        guard let inflated = StoredZlib.decompress(payload, maxOut: 1 << 20) else { return nil }
        return PngText(keyword: latin1(Array(data[..<keyEnd])), text: latin1(inflated))
    }

    private static func parseItxt(_ data: [UInt8]) -> PngText? {
        guard let keyEnd = data.firstIndex(of: 0), keyEnd > 0 else { return nil }
        var index = keyEnd + 1
        guard index + 1 < data.count else { return nil }
        let flag = data[index]
        let method = data[index + 1]
        index += 2
        guard let langEnd = data[index...].firstIndex(of: 0) else { return nil }
        index = langEnd + 1
        guard let transEnd = data[index...].firstIndex(of: 0) else { return nil }
        index = transEnd + 1
        guard index <= data.count else { return nil }
        var payload = Array(data[index...])
        if flag == 1 {
            guard method == 0, let inflated = StoredZlib.decompress(payload, maxOut: 1 << 20) else { return nil }
            payload = inflated
        } else if flag != 0 {
            return nil
        }
        guard let text = String(bytes: payload, encoding: .utf8) else { return nil }
        return PngText(keyword: latin1(Array(data[..<keyEnd])), text: text)
    }

    private static func keyword(type: String, data: [UInt8]) -> String? {
        switch type {
        case "tEXt": return parseText(data)?.keyword
        case "zTXt": return parseZtxt(data)?.keyword
        case "iTXt": return parseItxt(data)?.keyword
        default: return nil
        }
    }

    private static func ascii(_ bytes: [UInt8]) -> String {
        String(bytes: bytes, encoding: .ascii) ?? ""
    }
}

let marker = "VeilScan1."
let markerBytes: [UInt8] = [0x56, 0x53, 0x4C, 0x31]

func be32(_ value: UInt32) -> [UInt8] {
    [
        UInt8((value >> 24) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8(value & 0xFF),
    ]
}

func readBE32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
    return (UInt32(bytes[offset]) << 24)
        | (UInt32(bytes[offset + 1]) << 16)
        | (UInt32(bytes[offset + 2]) << 8)
        | UInt32(bytes[offset + 3])
}

func latin1(_ bytes: [UInt8]) -> String {
    var scalars: [Unicode.Scalar] = []
    scalars.reserveCapacity(bytes.count)
    for byte in bytes {
        if let scalar = Unicode.Scalar(UInt32(byte)) {
            scalars.append(scalar)
        }
    }
    return String(String.UnicodeScalarView(scalars))
}

func keepKey(_ key: String) -> Bool {
    let name = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if ["comment", "description", "message", "secret", "note", "veilscan", "hidden"].contains(name) {
        return true
    }
    for part in ["comment", "message", "secret", "hidden", "watermark"] where name.contains(part) {
        return true
    }
    return false
}

func shouldReplace(_ key: String) -> Bool {
    let name = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return name == "comment" || name == "veilscan"
}

func isPrintable(_ text: String) -> Bool {
    let scalars = Array(text.unicodeScalars)
    guard scalars.count >= 4 else { return false }
    var bad = 0
    for scalar in scalars {
        let value = scalar.value
        if value == 9 || value == 10 || value == 13 { continue }
        if value < 32 || value == 127 { bad += 1 }
    }
    return Double(bad) / Double(scalars.count) < 0.05
}

#if VEILSCAN_HIDE_SELFTEST
enum HideSelfTest {
    static func run() -> Int32 {
        var failed = 0
        func check(_ name: String, _ ok: Bool) {
            if !ok {
                failed += 1
                let line = "FAIL \(name)\n"
                FileHandle.standardError.write(Data(line.utf8))
            }
        }
        check("crc", ByteHash.crc32([UInt8]("123456789".utf8)) == 0xCBF4_3926)
        check("adler-empty", ByteHash.adler32([]) == 1)
        check("adler-wiki", ByteHash.adler32([UInt8]("Wikipedia".utf8)) == 0x11E6_0398)
        let sample = [UInt8]("stored-zlib".utf8)
        check("stored", StoredZlib.decompressStored(StoredZlib.compressStored(sample)) == sample)
        check("zlib", StoredZlib.decompress(StoredZlib.compress(sample), maxOut: sample.count) == sample)

        let filtered: [UInt8] = [1, 10, 20, 30, 30, 30, 30]
        if let rgb = try? PngImage.unfilter(filtered, width: 2, height: 1, channels: 3) {
            check("sub-filter", rgb == [10, 20, 30, 40, 50, 60])
        } else {
            check("sub-filter", false)
        }

        var pixels = [UInt8](repeating: 0, count: 16 * 16 * 3)
        for index in pixels.indices {
            pixels[index] = UInt8((index * 17 + 3) & 0xFF)
        }
        let raster = Raster(width: 16, height: 16, rgb: pixels)
        if let png = try? PngImage.encode(raster), let back = try? PngImage.raster(from: png) {
            check("png-pixels", back.rgb == pixels)
        } else {
            check("png-pixels", false)
        }

        let hello = HideRequest(
            file: Data(),
            raster: raster,
            exactPNG: false,
            message: "Hello hide",
            passphrase: "",
            method: .lsb
        )
        if let built = try? HideFormat.build(hello),
           let text = try? HideFormat.readSaved(file: built.bytes, passphrase: "", method: .lsb),
           let decoded = try? PngImage.raster(from: [UInt8](built.bytes)) {
            check("lsb-text", text == "Hello hide")
            var onlyLowBit = true
            for index in pixels.indices where (pixels[index] & 0xFE) != (decoded.rgb[index] & 0xFE) {
                onlyLowBit = false
            }
            check("lsb-high-bits", onlyLowBit)
        } else {
            check("lsb-text", false)
            check("lsb-high-bits", false)
        }

        let wide = HideRequest(
            file: Data(),
            raster: raster,
            exactPNG: false,
            message: String(repeating: "A", count: 40),
            passphrase: "",
            method: .lsb
        )
        if let built = try? HideFormat.build(wide),
           let text = try? HideFormat.readSaved(file: built.bytes, passphrase: "", method: .lsb) {
            check("lsb-rgb", text == String(repeating: "A", count: 40))
            check("lsb-rgb-note", built.note.contains("red, green, and blue"))
        } else {
            check("lsb-rgb", false)
            check("lsb-rgb-note", false)
        }

        let plain = [UInt8]("hello file contents".utf8)
        let trailer = HideRequest(
            file: Data(plain),
            raster: nil,
            exactPNG: false,
            message: "secret note",
            passphrase: "",
            method: .trailer
        )
        if let once = try? HideFormat.build(trailer) {
            check("trailer-prefix", once.bytes.starts(with: Data(plain)))
            check(
                "trailer-text",
                (try? HideFormat.readSaved(file: once.bytes, passphrase: "", method: .trailer)) == "secret note"
            )
            let again = HideRequest(
                file: once.bytes,
                raster: nil,
                exactPNG: false,
                message: "two",
                passphrase: "",
                method: .trailer
            )
            if let twice = try? HideFormat.build(again) {
                check("trailer-replace", (try? HideFormat.readSaved(file: twice.bytes, passphrase: "", method: .trailer)) == "two")
                check("trailer-not-nested", twice.bytes.count < once.bytes.count)
            } else {
                check("trailer-replace", false)
            }
        } else {
            check("trailer-prefix", false)
        }

        if let png = try? PngImage.encode(raster) {
            let chunked = HideRequest(
                file: Data(png),
                raster: raster,
                exactPNG: true,
                message: "chunk-msg",
                passphrase: "",
                method: .pngChunk
            )
            if let built = try? HideFormat.build(chunked),
               let back = try? PngImage.raster(from: [UInt8](built.bytes)) {
                check("chunk-pixels", back.rgb == pixels)
                check("chunk-text", (try? HideFormat.readSaved(file: built.bytes, passphrase: "", method: .pngChunk)) == "chunk-msg")
                let second = HideRequest(
                    file: built.bytes,
                    raster: raster,
                    exactPNG: true,
                    message: "two",
                    passphrase: "",
                    method: .pngChunk
                )
                if let replaced = try? HideFormat.build(second) {
                    let comments = PngImage.texts([UInt8](replaced.bytes)).filter {
                        $0.keyword.compare("Comment", options: .caseInsensitive) == .orderedSame
                    }
                    check("chunk-one", comments.count == 1 && comments[0].text == "two")
                } else {
                    check("chunk-one", false)
                }
            } else {
                check("chunk-pixels", false)
            }
        }

        let unicode = HideRequest(
            file: Data(plain),
            raster: nil,
            exactPNG: false,
            message: "héllo 你好",
            passphrase: "",
            method: .trailer
        )
        check(
            "unicode",
            (try? HideFormat.build(unicode)).flatMap {
                try? HideFormat.readSaved(file: $0.bytes, passphrase: "", method: .trailer)
            } == "héllo 你好"
        )

        #if canImport(CryptoKit)
        let sealed = HideRequest(
            file: Data(plain),
            raster: raster,
            exactPNG: false,
            message: "sealed message",
            passphrase: "correct horse",
            method: .trailer
        )
        if let built = try? HideFormat.build(sealed) {
            check(
                "seal-open",
                (try? HideFormat.readSaved(file: built.bytes, passphrase: "correct horse", method: .trailer)) == "sealed message"
            )
            var rejected = false
            do {
                _ = try HideFormat.readSaved(file: built.bytes, passphrase: "nope", method: .trailer)
            } catch {
                rejected = true
            }
            check("seal-reject", rejected)
            let lsb = HideRequest(
                file: Data(),
                raster: raster,
                exactPNG: true,
                message: "sealed message",
                passphrase: "correct horse",
                method: .lsb
            )
            if let hidden = try? HideFormat.build(lsb) {
                check(
                    "seal-lsb",
                    (try? HideFormat.readSaved(file: hidden.bytes, passphrase: "correct horse", method: .lsb)) == "sealed message"
                )
            } else {
                check("seal-lsb", false)
            }
        } else {
            check("seal-open", false)
        }
        #endif

        if failed == 0 {
            FileHandle.standardOutput.write(Data("hide ok\n".utf8))
        }
        return failed == 0 ? 0 : 1
    }
}
#endif
