import Foundation

public enum HideMethod: String, CaseIterable, Identifiable, Sendable {
    case lsb
    case pngMetadata
    case trailer

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .lsb: return "LSB"
        case .pngMetadata: return "PNG text"
        case .trailer: return "Trailer"
        }
    }

    public var detail: String {
        switch self {
        case .lsb:
            return "Low bits of a lossless PNG. The picture looks the same."
        case .pngMetadata:
            return "A PNG text chunk. Existing pixels are left as they are."
        case .trailer:
            return "Bytes after the file, with a header and a checksum."
        }
    }
}

public struct HideOutput: Sendable {
    public var bytes: [UInt8]
    public var filename: String
    public var method: HideMethod
    public var sealed: Bool
    public var note: String
}

public struct HideHit: Sendable {
    public var text: String?
    public var sealed: Bool
    public var rejected: Bool
    public var method: String
    public var layout: String
    public var box: DecodeBox?
    public var covered: Int
    public var offset: Int
    public var length: Int
}

public enum HideError: Error, Equatable, LocalizedError {
    case emptyMessage
    case messageTooLong
    case needsImage
    case imageTooSmall(pixels: Int, needed: Int)
    case unreadableImage
    case encodeFailed

    public var errorDescription: String? {
        switch self {
        case .emptyMessage:
            return "Enter a message to hide."
        case .messageTooLong:
            return "That message is too long. Keep it under 4000 bytes."
        case .needsImage:
            return "LSB and PNG text need an image. Use the file trailer for other files."
        case .imageTooSmall(let pixels, let needed):
            return "This image has \(pixels) pixels. Hiding this message in the low bits needs \(needed)."
        case .unreadableImage:
            return "This image could not be read."
        case .encodeFailed:
            return "The new PNG could not be written."
        }
    }
}

public enum HideMessage {
    public static let sealedNote = "A sealed message is present. A passphrase is required to read it."
    public static let rejectedNote = "A sealed message is present. The passphrase did not open it."

    public static func embed(
        data: [UInt8], name: String, message: String, method: HideMethod, passphrase: String = ""
    ) throws -> HideOutput {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { throw HideError.emptyMessage }
        if text.utf8.contains(0) { throw HideError.emptyMessage }
        if text.utf8.count > 4000 { throw HideError.messageTooLong }
        let sealed = !passphrase.isEmpty
        let record = makeRecord(Array(text.utf8), sealed: sealed, passphrase: passphrase)
        let bytes: [UInt8]
        let note: String
        switch method {
        case .lsb:
            let rgb = try loadRGB(data)
            let framed = frame(record)
            let needed = framed.count * 8
            let have = rgb.width * rgb.height
            if have < needed { throw HideError.imageTooSmall(pixels: have, needed: needed) }
            var pixels = rgb.pixels
            writeBits(&pixels, channels: 3, framed)
            guard let png = PNGWriter.encode(width: rgb.width, height: rgb.height, channels: 3, pixels: pixels) else {
                throw HideError.encodeFailed
            }
            bytes = png
            note = sealed
                ? "The message is sealed in the low bits of a new PNG. The original file was not changed, and no watermark was removed."
                : "The message is in the low bits of a new PNG. The original file was not changed, and no watermark was removed."
        case .pngMetadata:
            let chunk = sealed ? pngChunk("vshd", record) : pngChunk("tEXt", textChunk(text))
            if Container.sniffKind(data) == "png", let patched = insertBeforeIEND(data, chunk) {
                bytes = patched
                note = sealed
                    ? "The sealed message is in a PNG chunk. The pixels were not rewritten, and no watermark was removed."
                    : "The message is in a PNG comment. The pixels were not rewritten, and no watermark was removed."
            } else {
                let png = try coverPNG(data)
                guard let patched = insertBeforeIEND(png, chunk) else { throw HideError.encodeFailed }
                bytes = patched
                note = sealed
                    ? "The image was saved as a PNG with a sealed chunk. No watermark was removed."
                    : "The image was saved as a PNG with the message in a comment. No watermark was removed."
            }
        case .trailer:
            bytes = data + record
            note = sealed
                ? "The sealed message is appended after the file, with a checksum. No watermark was removed."
                : "The message is appended after the file, with a checksum. The original bytes come first. No watermark was removed."
        }
        return HideOutput(
            bytes: bytes, filename: hiddenName(name, method: method), method: method, sealed: sealed, note: note)
    }

    public static func read(data: [UInt8], passphrase: String? = nil) -> HideHit? {
        if let hit = readTrailer(data, passphrase: passphrase) { return hit }
        return readPrivateChunk(data, passphrase: passphrase)
    }

    public static func read(raster: Raster, passphrase: String? = nil) -> HideHit? {
        let ch = raster.channels
        guard raster.width > 0, raster.height > 0, ch == 1 || ch >= 3 else { return nil }
        let count = raster.width * raster.height
        let maxBytes = min(count / 8, 4 + 14 + 4096)
        if maxBytes < 18 { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(maxBytes)
        var acc: UInt8 = 0
        var filled = 0
        let src = raster.pixels
        for i in 0..<(maxBytes * 8) {
            acc = (acc << 1) | (src[i * ch] & 1)
            filled += 1
            if filled == 8 {
                bytes.append(acc)
                acc = 0
                filled = 0
            }
        }
        if bytes.count < 18 { return nil }
        let length = bytes.u32le(0)
        if length < 14 || length > 4096 || 4 + length > bytes.count { return nil }
        let record = Array(bytes[4..<(4 + length)])
        guard let parsed = parse(record, at: 0), parsed.total == record.count else { return nil }
        let used = min(count, (4 + length) * 8)
        let width = raster.width
        let box = DecodeBox(
            x: 0, y: 0, w: min(width, used), h: min(raster.height, max(1, (used + width - 1) / width)))
        return interpret(
            parsed, passphrase: passphrase, method: "lsb", box: box, covered: used, offset: 0)
    }

    public static func coveredPixels(_ raster: Raster) -> Int {
        read(raster: raster, passphrase: nil)?.covered ?? 0
    }

    private struct Parsed {
        var flags: UInt8
        var body: [UInt8]
        var total: Int
    }

    private static let magic = Array("VSH1".utf8)

    private static func makeRecord(_ plain: [UInt8], sealed: Bool, passphrase: String) -> [UInt8] {
        let body = sealed ? seal(plain, passphrase: passphrase, salt: randomSalt()) : plain
        var raw = magic
        raw.append(sealed ? 1 : 0)
        raw.append(0)
        appendLE(&raw, UInt32(body.count))
        raw.append(contentsOf: body)
        appendLE(&raw, CRC32.checksum(raw))
        return raw
    }

    private static func frame(_ record: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        appendLE(&out, UInt32(record.count))
        out.append(contentsOf: record)
        return out
    }

    private static func parse(_ data: [UInt8], at: Int) -> Parsed? {
        if at < 0 || at + 14 > data.count || !data.hasBytes(magic, at: at) { return nil }
        let flags = data[at + 4]
        if flags > 1 || data[at + 5] != 0 { return nil }
        let bodyLen = data.u32le(at + 6)
        if bodyLen < 0 || bodyLen > 4096 { return nil }
        let total = 14 + bodyLen
        if at + total > data.count { return nil }
        let crcAt = at + 10 + bodyLen
        let crc = CRC32.checksum(Array(data[at..<crcAt]))
        if crc != readLE(data, crcAt) { return nil }
        return Parsed(flags: flags, body: Array(data[(at + 10)..<crcAt]), total: total)
    }

    private static func interpret(
        _ parsed: Parsed, passphrase: String?, method: String, box: DecodeBox?, covered: Int, offset: Int
    ) -> HideHit? {
        let layout = "hide-\(method)"
        if parsed.flags == 0 {
            guard let text = String(bytes: parsed.body, encoding: .utf8), !text.isEmpty else { return nil }
            return HideHit(
                text: text, sealed: false, rejected: false, method: method, layout: layout, box: box,
                covered: covered, offset: offset, length: parsed.total)
        }
        let given = passphrase.flatMap { $0.isEmpty ? nil : $0 }
        if let given, let plain = unseal(parsed.body, passphrase: given),
            let text = String(bytes: plain, encoding: .utf8), !text.isEmpty
        {
            return HideHit(
                text: text, sealed: true, rejected: false, method: method, layout: layout, box: box,
                covered: covered, offset: offset, length: parsed.total)
        }
        if parsed.body.count < 24 { return nil }
        return HideHit(
            text: nil, sealed: true, rejected: given != nil, method: method, layout: layout, box: box,
            covered: covered, offset: offset, length: parsed.total)
    }

    private static func readTrailer(_ data: [UInt8], passphrase: String?) -> HideHit? {
        let window = min(data.count, 14 + 4096 + 48)
        if window < 14 { return nil }
        let start = data.count - window
        var i = start
        while i + 14 <= data.count {
            if let parsed = parse(data, at: i), i + parsed.total == data.count {
                return interpret(
                    parsed, passphrase: passphrase, method: "trailer", box: nil, covered: 0, offset: i)
            }
            i += 1
        }
        return nil
    }

    private static func readPrivateChunk(_ data: [UInt8], passphrase: String?) -> HideHit? {
        guard data.starts(withBytes: Container.pngMagic) else { return nil }
        let n = data.count
        var pos = 8
        while pos + 8 <= n {
            let length = data.u32be(pos)
            let start = pos + 8
            let end = start + length
            if end + 4 > n { return nil }
            let type = Array(data[(pos + 4)..<(pos + 8)]).latin1String()
            if type == "IEND" { return nil }
            if type == "vshd", let parsed = parse(data, at: start), parsed.total == length {
                return interpret(
                    parsed, passphrase: passphrase, method: "png", box: nil, covered: 0, offset: pos)
            }
            pos = end + 4
        }
        return nil
    }

    private static func loadRGB(_ data: [UInt8]) throws -> Raster {
        let decoded: DecodedImage
        do {
            decoded = try ImageCodec.decode(data)
        } catch {
            let kind = Container.sniffKind(data)
            if kind == "unknown" || Container.huntOnlyKinds[kind] != nil { throw HideError.needsImage }
            throw HideError.unreadableImage
        }
        return decoded.rgb()
    }

    private static func coverPNG(_ data: [UInt8]) throws -> [UInt8] {
        let rgb = try loadRGB(data)
        guard let png = PNGWriter.encode(width: rgb.width, height: rgb.height, channels: 3, pixels: rgb.pixels) else {
            throw HideError.encodeFailed
        }
        return png
    }

    private static func textChunk(_ text: String) -> [UInt8] {
        var payload = Array("comment".utf8)
        payload.append(0)
        payload.append(contentsOf: Array(text.utf8))
        return payload
    }

    private static func pngChunk(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        appendBE(&out, UInt32(payload.count))
        var body = Array(type.utf8)
        body.append(contentsOf: payload)
        out.append(contentsOf: body)
        appendBE(&out, CRC32.checksum(body))
        return out
    }

    private static func insertBeforeIEND(_ data: [UInt8], _ chunk: [UInt8]) -> [UInt8]? {
        guard let end = HuntCarve.pngIENDEnd(data), end >= 12, data.hasBytes(Array("IEND".utf8), at: end - 8) else {
            return nil
        }
        let at = end - 12
        var out = Array(data[..<at])
        out.append(contentsOf: chunk)
        out.append(contentsOf: data[at...])
        return out
    }

    private static func writeBits(_ pixels: inout [UInt8], channels: Int, _ framed: [UInt8]) {
        var index = 0
        for byte in framed {
            var shift = 7
            while shift >= 0 {
                let bit = UInt8((Int(byte) >> shift) & 1)
                let at = index * channels
                pixels[at] = (pixels[at] & 0xFE) | bit
                index += 1
                shift -= 1
            }
        }
    }

    private static func seal(_ plain: [UInt8], passphrase: String, salt: [UInt8]) -> [UInt8] {
        let key = digest(salt + Array(passphrase.utf8))
        let cipher = xorStream(plain, key: key)
        var body = salt
        body.append(contentsOf: cipher)
        body.append(contentsOf: Array(digest(key + body).prefix(8)))
        return body
    }

    private static func unseal(_ body: [UInt8], passphrase: String) -> [UInt8]? {
        if body.count < 24 { return nil }
        let salt = Array(body[..<16])
        let mac = Array(body.suffix(8))
        let saltAndCipher = Array(body.dropLast(8))
        let key = digest(salt + Array(passphrase.utf8))
        if Array(digest(key + saltAndCipher).prefix(8)) != mac { return nil }
        return xorStream(Array(saltAndCipher.dropFirst(16)), key: key)
    }

    private static func xorStream(_ data: [UInt8], key: [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(data.count)
        var counter: UInt32 = 0
        var block: [UInt8] = []
        var at = 0
        for byte in data {
            if at == block.count {
                var material = key
                appendBE(&material, counter)
                block = digest(material)
                counter += 1
                at = 0
            }
            out.append(byte ^ block[at])
            at += 1
        }
        return out
    }

    private static func digest(_ data: [UInt8]) -> [UInt8] {
        var hasher = SHA256()
        hasher.update(data)
        return hasher.finalize()
    }

    private static func randomSalt() -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }

    private static func hiddenName(_ name: String, method: HideMethod) -> String {
        let base = name.split(separator: "/").last.map(String.init) ?? name
        let dot = base.lastIndex(of: ".")
        let stem: String
        let ext: String
        if let dot, dot != base.startIndex {
            stem = String(base[..<dot])
            ext = String(base[base.index(after: dot)...])
        } else {
            stem = base
            ext = ""
        }
        let root = stem.isEmpty ? "hidden" : stem
        switch method {
        case .lsb, .pngMetadata:
            return root + "-hidden.png"
        case .trailer:
            return ext.isEmpty ? root + "-hidden" : root + "-hidden." + ext
        }
    }

    private static func appendLE(_ out: inout [UInt8], _ value: UInt32) {
        out.append(UInt8(value & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 24) & 0xFF))
    }

    private static func appendBE(_ out: inout [UInt8], _ value: UInt32) {
        out.append(UInt8((value >> 24) & 0xFF))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8(value & 0xFF))
    }

    private static func readLE(_ data: [UInt8], _ index: Int) -> UInt32 {
        UInt32(data[index]) | (UInt32(data[index + 1]) << 8) | (UInt32(data[index + 2]) << 16)
            | (UInt32(data[index + 3]) << 24)
    }
}
