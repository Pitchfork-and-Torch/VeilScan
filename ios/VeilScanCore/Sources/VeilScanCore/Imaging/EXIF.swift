/// One EXIF value, typed the way Pillow types it.
public enum EXIFValue: Equatable, Sendable {
    /// BYTE and UNDEFINED fields: the raw bytes (Python `bytes`).
    case bytes([UInt8])
    /// ASCII fields: Latin-1 text with one trailing NUL removed (Python `str`).
    case string(String)
    /// SHORT, LONG, IFD, LONG8 and the signed integer fields (Python `int`).
    case int(Int)
    /// FLOAT and DOUBLE fields (Python `float`).
    case double(Double)
    /// RATIONAL and SRATIONAL fields (Pillow `IFDRational`).
    case rational(numerator: Int, denominator: Int)
    /// A field holding more than one value (Python `tuple`).
    case list([EXIFValue])
}

public struct EXIFEntry: Equatable, Sendable {
    public var tag: Int
    /// TIFF field type as stored in the file (1 BYTE, 2 ASCII, 3 SHORT, ...).
    public var type: Int
    public var value: EXIFValue

    public init(tag: Int, type: Int, value: EXIFValue) {
        self.tag = tag
        self.type = type
        self.value = value
    }
}

/// The directories of one EXIF block, read the way Pillow's `Image.Exif` reads them.
///
/// `entries` is IFD0, which is what `im.getexif().items()` walks. `exif` is the Exif sub-IFD that
/// `getexif().get_ifd(0x8769)` returns, `gps` is `get_ifd(0x8825)` and `thumbnail` is
/// `get_ifd(ExifTags.IFD.IFD1)`. Each list is in the order Pillow iterates that directory. A tag
/// that appears twice in a directory keeps its first value. A field with one value is that value;
/// a field with several is a `.list`, except where Pillow's tag table says the tag holds exactly
/// one value, in which case the first one is kept.
public struct EXIFDirectory: Sendable {
    public var bigEndian: Bool
    public var entries: [EXIFEntry]
    public var exif: [EXIFEntry]
    public var gps: [EXIFEntry]
    public var thumbnail: [EXIFEntry]

    /// The IFD0 value of a tag.
    public subscript(tag: Int) -> EXIFValue? {
        entries.first { $0.tag == tag }?.value
    }
}

public enum EXIF {
    /// The TIFF-structured EXIF block of an image file, without any "Exif\0\0" prefix.
    ///
    /// Covers what Pillow puts in `im.info["exif"]`: the APP1 segments of a JPEG, the eXIf chunk or
    /// the "Raw profile type exif" text of a PNG, and the EXIF chunk of a WebP. For a TIFF the file
    /// is its own block. Nil when the file carries none.
    public static func payload(in data: [UInt8]) -> [UInt8]? {
        if TIFF.isTIFF(data) { return data }
        guard let source = try? EXIFSource.find(in: data), let block = source.exif else { return nil }
        let stripped = stripPrefix(block)
        return stripped.isEmpty ? nil : stripped
    }

    /// What Pillow's `im.getexif().get(0x0112)` holds once the image is loaded, as an integer:
    /// the Orientation tag of IFD0, or else the first `tiff:Orientation` of the XMP packet.
    ///
    /// Nil when there is no orientation, when its value is not a whole number, and when Pillow fails
    /// to read the EXIF block. Nil for a TIFF whose orientation is 2 to 8 too: Pillow applies it
    /// while loading and removes the tag, and the TIFF reader here returns the pixels already turned.
    public static func orientation(in data: [UInt8]) -> Int? {
        (try? orientationChecked(in: data)) ?? nil
    }

    /// `orientation(in:)` that throws where `im.getexif()` raises, with Pillow's error text.
    public static func orientationChecked(in data: [UInt8]) throws -> Int? {
        if TIFF.isTIFF(data) {
            guard let reader = try? EXIFReader(block: data), let raw = reader.firstRaw(tag: 0x0112),
                let value = EXIFReader.value(raw, group: nil, bigEndian: reader.bigEndian),
                let o = wholeNumber(value), !(2...8).contains(o)
            else { return nil }
            return o
        }
        guard let source = try EXIFSource.find(in: data) else { return nil }
        var swallow = false
        if source.isJPEG && !source.hasDPI && source.exif != nil {
            // A JPEG without a JFIF density reads its EXIF while opening, and keeps whatever that
            // gave even when it failed.
            swallow = true
        }
        if let block = source.exif {
            let directory: EXIFReader?
            do {
                directory = try EXIFReader(block: block)
            } catch {
                if swallow { return nil }
                throw error
            }
            if let directory, let raw = directory.firstRaw(tag: 0x0112) {
                guard let value = EXIFReader.value(raw, group: nil, bigEndian: directory.bigEndian) else { return nil }
                return wholeNumber(value)
            }
        }
        guard let xmp = source.xmp else { return nil }
        return xmpOrientation(xmp)
    }

    /// Read a TIFF-structured EXIF block. Nil when Pillow refuses the block.
    public static func parse(_ tiff: [UInt8]) -> EXIFDirectory? {
        guard let reader = try? EXIFReader(block: tiff) else { return nil }
        return reader.directory()
    }

    /// Pillow removes one or two "Exif\0\0" prefixes.
    static func stripPrefix(_ block: [UInt8]) -> [UInt8] {
        let prefix: [UInt8] = [0x45, 0x78, 0x69, 0x66, 0, 0]
        var start = 0
        for _ in 0..<2 where block.hasBytes(prefix, at: start) { start += 6 }
        return start == 0 ? block : Array(block[start...])
    }

    /// The integer a numeric value equals, as a Python dict lookup would match it.
    static func wholeNumber(_ value: EXIFValue) -> Int? {
        switch value {
        case .int(let v):
            return v
        case .double(let v):
            return v == v.rounded() && abs(v) < 1e15 ? Int(v) : nil
        case .rational(let n, let d):
            return d != 0 && n % d == 0 ? n / d : nil
        default:
            return nil
        }
    }

    /// `re.search(r'tiff:Orientation(="|>)([0-9])', xmp)`.
    static func xmpOrientation(_ xmp: [UInt8]) -> Int? {
        let key = Array("tiff:Orientation".utf8)
        var from = 0
        while true {
            let at = xmp.find(key, from: from)
            if at < 0 { return nil }
            var i = at + key.count
            var matched = false
            if i < xmp.count && xmp[i] == 0x3E {
                i += 1
                matched = true
            } else if i + 1 < xmp.count && xmp[i] == 0x3D && xmp[i + 1] == 0x22 {
                i += 2
                matched = true
            }
            if matched && i < xmp.count && xmp[i] >= 0x30 && xmp[i] <= 0x39 { return Int(xmp[i]) - 0x30 }
            from = at + 1
        }
    }
}

/// Where a file keeps its EXIF block and XMP packet, as Pillow's `im.info` would hold them.
struct EXIFSource {
    var exif: [UInt8]?
    var xmp: [UInt8]?
    var isJPEG = false
    /// A JPEG whose JFIF header gave a density.
    var hasDPI = false

    static func find(in data: [UInt8]) throws -> EXIFSource? {
        if PNG.isPNG(data) { return try png(data) }
        if data.count >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF { return jpeg(data) }
        if WebP.isWebP(data) {
            let meta = WebP.metadata(data)
            return EXIFSource(exif: meta.exif, xmp: meta.xmp)
        }
        return nil
    }

    /// The marker walk of Pillow's JPEG open, up to the first scan.
    private static func jpeg(_ data: [UInt8]) -> EXIFSource? {
        var out = EXIFSource(isJPEG: true)
        var fp = ByteReader(data, at: 3)
        var s: UInt8? = 0xFF
        let exifTag = Array("Exif".utf8) + [0, 0]
        let xmpTag = Array("http://ns.adobe.com/xap/1.0/".utf8) + [0]
        while let lead = s {
            if lead != 0xFF {
                s = fp.byte()
                continue
            }
            guard let code = fp.byte() else { break }
            switch code {
            case 0xC8, 0xD0...0xD9, 0xF0...0xFD:
                s = fp.byte()
            case 0xC0...0xFE:
                let head = fp.read(2)
                guard head.count == 2 else { return nil }
                let n = head.u16be(0) - 2
                let body = fp.read(n)
                if n > 0 && body.count < n { return nil }
                if code == 0xE0 && body.starts(withBytes: Array("JFIF".utf8)) {
                    if body.count < 7 { return nil }
                    if body.count >= 12 && (body[7] == 1 || body[7] == 2) { out.hasDPI = true }
                } else if code == 0xE1 && body.starts(withBytes: exifTag) {
                    // Further Exif segments continue the first one.
                    if out.exif != nil {
                        out.exif!.append(contentsOf: body[6...])
                    } else {
                        out.exif = body
                    }
                } else if code == 0xE1 && body.starts(withBytes: xmpTag) {
                    out.xmp = Array(body[xmpTag.count...])
                }
                if code == 0xDA { return out }
                s = fp.byte()
            case 0xFF:
                s = 0xFF
            case 0x00:
                s = fp.byte()
            default:
                return nil
            }
        }
        return out
    }

    private static func png(_ data: [UInt8]) throws -> EXIFSource? {
        var out = EXIFSource()
        var rawProfile: [UInt8]?
        // Text stored under the XMP keyword, which Pillow searches before the iTXt packet bytes.
        var xmlText: [UInt8]?
        var packet: [UInt8]?
        var textExif = false
        for chunk in PNG.chunks(data) {
            guard chunk.complete, chunk.crcOK else { break }
            if chunk.type == "IEND" { break }
            let body = Array(data[chunk.dataStart..<chunk.dataEnd])
            switch chunk.type {
            case "eXIf":
                out.exif = Array("Exif".utf8) + [0, 0] + body
                textExif = false
            case "tEXt", "zTXt":
                let cut = body.firstIndex(of: 0)
                let key = cut.map { Array(body[..<$0]) } ?? body
                var value = cut.map { Array(body[($0 + 1)...]) } ?? []
                if chunk.type == "zTXt" {
                    guard value.first ?? 0 == 0 else { return nil }
                    value = inflated(Array(value.dropFirst())) ?? []
                }
                if key.isEmpty { continue }
                let name = key.latin1String()
                if name == "exif" {
                    // tEXt keeps the bytes; zTXt stores text, which the EXIF reader cannot take.
                    out.exif = value
                    textExif = chunk.type == "zTXt"
                } else if name == "Raw profile type exif" {
                    rawProfile = value
                } else if name == "XML:com.adobe.xmp" {
                    xmlText = value
                }
            case "iTXt":
                guard let cut = body.firstIndex(of: 0) else { continue }
                let key = Array(body[..<cut])
                let rest = Array(body[(cut + 1)...])
                guard rest.count >= 2 else { continue }
                let compressed = rest[0]
                let method = rest[1]
                let fields = Array(rest[2...])
                guard let a = fields.firstIndex(of: 0) else { continue }
                guard let b = fields[(a + 1)...].firstIndex(of: 0) else { continue }
                let language = Array(fields[..<a])
                let translated = Array(fields[(a + 1)..<b])
                var value = Array(fields[(b + 1)...])
                if compressed != 0 {
                    guard method == 0, let plain = inflated(value) else { continue }
                    value = plain
                }
                let name = key.latin1String()
                if name == "XML:com.adobe.xmp" { packet = value }
                guard language.utf8String() != nil, translated.utf8String() != nil, value.utf8String() != nil else {
                    continue
                }
                if name == "exif" {
                    out.exif = value
                    textExif = true
                } else if name == "Raw profile type exif" {
                    rawProfile = value
                } else if name == "XML:com.adobe.xmp" {
                    xmlText = value
                }
            default:
                break
            }
        }
        if textExif { throw ImageDecodeError("cannot use a bytes pattern on a string-like object") }
        if out.exif == nil, let rawProfile { out.exif = try fromHex(rawProfile) }
        if let xmlText, !xmlText.isEmpty {
            out.xmp = xmlText
        } else {
            out.xmp = packet
        }
        return out
    }

    private static func inflated(_ data: [UInt8]) -> [UInt8]? {
        let result = Inflate.decode(data, format: .zlib, limit: 1 << 20)
        if result.failed || result.overLimit { return nil }
        return result.output
    }

    /// The hex payload of an ImageMagick raw profile: the text after its third line break.
    private static func fromHex(_ text: [UInt8]) throws -> [UInt8] {
        var lines = 0
        var start = text.count
        for (i, c) in text.enumerated() where c == 0x0A {
            lines += 1
            if lines == 3 {
                start = i + 1
                break
            }
        }
        // Python joins the remaining lines before parsing, so positions count without line breaks.
        let hex = text[min(start, text.count)...].filter { $0 != 0x0A }
        func digit(_ c: UInt8) -> Int? {
            switch c {
            case 0x30...0x39: return Int(c) - 0x30
            case 0x41...0x46: return Int(c) - 0x41 + 10
            case 0x61...0x66: return Int(c) - 0x61 + 10
            default: return nil
            }
        }
        func space(_ c: UInt8) -> Bool { c == 0x20 || (c >= 0x09 && c <= 0x0D) }
        var out: [UInt8] = []
        var i = 0
        while i < hex.count {
            if space(hex[i]) {
                i += 1
                continue
            }
            guard let top = digit(hex[i]) else {
                throw ImageDecodeError("non-hexadecimal number found in fromhex() arg at position \(i)")
            }
            guard i + 1 < hex.count, let bottom = digit(hex[i + 1]) else {
                throw ImageDecodeError("non-hexadecimal number found in fromhex() arg at position \(i + 1)")
            }
            out.append(UInt8(top << 4 | bottom))
            i += 2
        }
        return out
    }
}

/// Pillow's `Exif.load` over one block.
struct EXIFReader {
    struct Raw {
        var tag: Int
        var type: Int
        var bytes: [UInt8]
    }

    let data: [UInt8]
    let bigEndian: Bool
    private(set) var ifd0: [Raw] = []
    private(set) var next = 0

    /// Nil for an empty block. Throws where Pillow raises on the header.
    init?(block: [UInt8]) throws {
        let data = EXIF.stripPrefix(block)
        if data.isEmpty { return nil }
        let head = Array(data.prefix(8))
        guard TIFF.isTIFF(head) else {
            throw ImageDecodeError("not a TIFF file (header \(EXIFReader.bytesRepr(head)) not valid)")
        }
        bigEndian = head[0] == 0x4D
        self.data = data
        // Pillow takes the third byte alone as the BigTIFF mark, then finds no offset to read.
        if head[2] == 43 { throw ImageDecodeError("unpack requires a buffer of 8 bytes") }
        guard head.count == 8 else { throw ImageDecodeError("unpack requires a buffer of 4 bytes") }
        next = u32(head, 4)
        let loaded = load(at: next)
        ifd0 = loaded.entries
        if let n = loaded.next { next = n }
    }

    private func u16(_ b: [UInt8], _ i: Int) -> Int { bigEndian ? b.u16be(i) : b.u16le(i) }
    private func u32(_ b: [UInt8], _ i: Int) -> Int { bigEndian ? b.u32be(i) : b.u32le(i) }

    static let unitSize: [Int: Int] = [
        1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4, 16: 8,
    ]

    /// One directory. A short read ends the walk and keeps the fields read so far.
    func load(at offset: Int) -> (entries: [Raw], next: Int?) {
        var out: [Raw] = []
        var seen = Set<Int>()
        guard offset >= 0, offset + 2 <= data.count else { return (out, nil) }
        let count = u16(data, offset)
        var pos = offset + 2
        var total = 0
        for _ in 0..<count {
            guard pos + 12 <= data.count else { return (out, nil) }
            let tag = u16(data, pos)
            let type = u16(data, pos + 2)
            let n = u32(data, pos + 4)
            let inline = pos + 8
            pos += 12
            if seen.contains(tag) { continue }
            guard let unit = EXIFReader.unitSize[type] else { continue }
            let size = n * unit
            let bytes: [UInt8]
            if size > 4 {
                let at = u32(data, inline)
                total += size
                if total > data.count { continue }
                guard at + size <= data.count else { return (out, nil) }
                bytes = Array(data[at..<at + size])
            } else {
                bytes = Array(data[inline..<inline + size])
            }
            if bytes.isEmpty { continue }
            seen.insert(tag)
            out.append(Raw(tag: tag, type: type, bytes: bytes))
        }
        guard pos + 4 <= data.count else { return (out, nil) }
        return (out, u32(data, pos))
    }

    func firstRaw(tag: Int) -> Raw? {
        ifd0.first { $0.tag == tag }
    }

    /// Tags Pillow's table declares as holding exactly one value, per directory group.
    private static let single: [Int: Set<Int>] = [
        0: [
            254, 255, 256, 257, 259, 262, 263, 264, 265, 266, 269, 270, 271, 272, 274, 277, 278, 282, 283, 284, 285,
            286, 287, 288, 289, 290, 292, 293, 296, 305, 306, 315, 316, 317, 322, 323, 332, 333, 334, 337, 347, 512,
            513, 514, 515, 531, 32995, 32997, 32998, 33432, 33723, 34665, 34675, 34853, 36864, 37724, 40960, 40965,
            41730, 45056, 45057, 45058, 45060, 45313, 45569, 45570, 45571, 45572, 45573, 45574, 45575, 45576, 45577,
            45578, 45579, 45580, 45581, 50741, 50780, 50839,
        ],
        34665: [36864, 40960, 40965, 41730],
        34853: [5, 6, 11, 13, 15, 17, 24, 26, 30, 31],
        40965: [1, 2],
    ]

    /// Names Pillow turns into numbers when they arrive as text.
    private static let names: [Int: [String: Int]] = [
        259: [
            "Uncompressed": 1, "CCITT 1d": 2, "Group 3 Fax": 3, "Group 4 Fax": 4, "LZW": 5, "JPEG": 6,
            "PackBits": 32773,
        ],
        262: [
            "WhiteIsZero": 0, "BlackIsZero": 1, "RGB": 2, "RGB Palette": 3, "Transparency Mask": 4, "CMYK": 5,
            "YCbCr": 6, "CieLAB": 8, "CFA": 32803, "LinearRaw": 32892,
        ],
        284: ["Contiguous": 1, "Separate": 2],
        296: ["none": 1, "inch": 2, "cm": 3],
        317: ["none": 1, "Horizontal Differencing": 2],
        50741: ["Unsafe": 0, "Safe": 1],
    ]

    /// The value Pillow hands out for a field. Nil where Pillow cannot store it.
    static func value(_ raw: Raw, group: Int?, bigEndian: Bool) -> EXIFValue? {
        let b = raw.bytes
        func u(_ i: Int, _ size: Int) -> UInt64 {
            var v: UInt64 = 0
            for k in 0..<size {
                let byte = UInt64(b[i + (bigEndian ? k : size - 1 - k)])
                v = v << 8 | byte
            }
            return v
        }
        var values: [EXIFValue] = []
        switch raw.type {
        case 1, 7:
            return .bytes(b)
        case 2:
            let text = (b.last == 0 ? Array(b.dropLast()) : b).latin1String()
            if group == nil, let table = names[raw.tag], let number = table[text] { return .int(number) }
            return .string(text)
        case 3:
            for i in 0..<b.count / 2 { values.append(.int(Int(u(i * 2, 2)))) }
        case 4, 13:
            for i in 0..<b.count / 4 { values.append(.int(Int(u(i * 4, 4)))) }
        case 6:
            for i in 0..<b.count { values.append(.int(Int(Int8(bitPattern: b[i])))) }
        case 8:
            for i in 0..<b.count / 2 { values.append(.int(Int(Int16(bitPattern: UInt16(u(i * 2, 2)))))) }
        case 9:
            for i in 0..<b.count / 4 { values.append(.int(Int(Int32(bitPattern: UInt32(u(i * 4, 4)))))) }
        case 16:
            for i in 0..<b.count / 8 { values.append(.int(Int(clamping: u(i * 8, 8)))) }
        case 11:
            for i in 0..<b.count / 4 { values.append(.double(Double(Float(bitPattern: UInt32(u(i * 4, 4)))))) }
        case 12:
            for i in 0..<b.count / 8 { values.append(.double(Double(bitPattern: u(i * 8, 8)))) }
        case 5:
            for i in 0..<b.count / 8 {
                values.append(.rational(numerator: Int(u(i * 8, 4)), denominator: Int(u(i * 8 + 4, 4))))
            }
        case 10:
            for i in 0..<b.count / 8 {
                values.append(
                    .rational(
                        numerator: Int(Int32(bitPattern: UInt32(u(i * 8, 4)))),
                        denominator: Int(Int32(bitPattern: UInt32(u(i * 8 + 4, 4))))))
            }
        default:
            return nil
        }
        guard let first = values.first else { return nil }
        if values.count == 1 { return first }
        if single[group ?? 0]?.contains(raw.tag) ?? false {
            // PhotometricInterpretation with several values is the one tag Pillow drops.
            return raw.tag == 262 && group == nil ? nil : first
        }
        return .list(values)
    }

    private func entries(_ raws: [Raw], group: Int?) -> [EXIFEntry] {
        var out: [EXIFEntry] = []
        for raw in raws {
            guard let value = EXIFReader.value(raw, group: group, bigEndian: bigEndian) else { continue }
            out.append(EXIFEntry(tag: raw.tag, type: raw.type, value: value))
        }
        return out
    }

    /// A sub-directory named by the IFD0 tag `pointer`.
    private func subdirectory(_ pointer: Int) -> [EXIFEntry] {
        guard let raw = firstRaw(tag: pointer),
            case .int(let offset)? = EXIFReader.value(raw, group: nil, bigEndian: bigEndian), offset >= 0
        else { return [] }
        let raws = PySetOrder.sorted(load(at: offset).entries) { $0.tag }
        return entries(raws, group: pointer)
    }

    func directory() -> EXIFDirectory {
        var thumbnail: [EXIFEntry] = []
        if next != 0 {
            thumbnail = entries(PySetOrder.sorted(load(at: next).entries) { $0.tag }, group: nil)
        }
        return EXIFDirectory(
            bigEndian: bigEndian, entries: entries(PySetOrder.sorted(ifd0) { $0.tag }, group: nil),
            exif: subdirectory(0x8769), gps: subdirectory(0x8825), thumbnail: thumbnail)
    }

    /// Python `repr` of a bytes object.
    static func bytesRepr(_ bytes: [UInt8]) -> String {
        let quote: UInt8 = bytes.contains(0x27) && !bytes.contains(0x22) ? 0x22 : 0x27
        let hex = Array("0123456789abcdef".utf8)
        var out: [UInt8] = [0x62, quote]
        for c in bytes {
            switch c {
            case quote, 0x5C:
                out += [0x5C, c]
            case 0x09:
                out += [0x5C, 0x74]
            case 0x0A:
                out += [0x5C, 0x6E]
            case 0x0D:
                out += [0x5C, 0x72]
            case 0x20...0x7E:
                out.append(c)
            default:
                out += [0x5C, 0x78, hex[Int(c >> 4)], hex[Int(c & 15)]]
            }
        }
        out.append(quote)
        return String(decoding: out, as: UTF8.self)
    }
}

/// The order in which CPython iterates a set of small integers built from keys in a given order.
///
/// Pillow walks EXIF tags through such a set, so the order tags come out in depends on the set's
/// hash table, not on the file.
enum PySetOrder {
    private struct Table {
        var slots: [Int?] = [Int?](repeating: nil, count: 8)
        var used = 0
        var mask: Int { slots.count - 1 }

        /// Insert without looking for an equal key.
        private static func place(_ key: Int, into slots: inout [Int?]) {
            let mask = slots.count - 1
            var perturb = UInt(bitPattern: key)
            var i = key & mask
            while true {
                if slots[i] == nil {
                    slots[i] = key
                    return
                }
                if i + 9 <= mask {
                    for j in 1...9 where slots[i + j] == nil {
                        slots[i + j] = key
                        return
                    }
                }
                perturb >>= 5
                i = Int(truncatingIfNeeded: UInt(bitPattern: i &* 5 &+ 1) &+ perturb) & mask
            }
        }

        mutating func resize(minUsed: Int) {
            var size = 8
            while size <= minUsed { size <<= 1 }
            var fresh = [Int?](repeating: nil, count: size)
            for case let key? in slots { Table.place(key, into: &fresh) }
            slots = fresh
        }

        mutating func add(_ key: Int) {
            let mask = self.mask
            var perturb = UInt(bitPattern: key)
            var i = key & mask
            while true {
                let probes = i + 9 <= mask ? 9 : 0
                for j in 0...probes {
                    if slots[i + j] == nil {
                        slots[i + j] = key
                        used += 1
                        if used * 5 >= mask * 3 { resize(minUsed: used > 50000 ? used * 2 : used * 4) }
                        return
                    }
                    if slots[i + j] == key { return }
                }
                perturb >>= 5
                i = Int(truncatingIfNeeded: UInt(bitPattern: i &* 5 &+ 1) &+ perturb) & mask
            }
        }

        /// `set(dict)`: one resize up front, then the keys in dict order.
        init(keys: [Int]) {
            if keys.count * 5 >= mask * 3 { resize(minUsed: keys.count * 2) }
            for key in keys { add(key) }
        }

        /// A copy made by `set | set()`: a fresh table filled in this table's slot order.
        func copied() -> Table {
            var out = Table(keys: [])
            if used == 0 { return out }
            if used * 5 >= out.mask * 3 { out.resize(minUsed: used * 2) }
            if out.slots.count == slots.count {
                out.slots = slots
            } else {
                for case let key? in slots { Table.place(key, into: &out.slots) }
            }
            out.used = used
            return out
        }

        var order: [Int] { slots.compactMap { $0 } }
    }

    /// Keys of one directory in the order `dict(directory)` visits them.
    static func directoryOrder(_ keys: [Int]) -> [Int] {
        Table(keys: keys).copied().order
    }

    /// Keys of an `Exif` object in the order `items()` visits them: the tags already read
    /// (`loaded`, in the order they were read) and then the directory's remaining tags.
    static func exifOrder(loaded: [Int], remaining: [Int]) -> [Int] {
        var table = Table(keys: loaded)
        for key in directoryOrder(remaining) { table.add(key) }
        return table.order
    }

    static func sorted<T>(_ items: [T], key: (T) -> Int) -> [T] {
        var byKey: [Int: T] = [:]
        for item in items where byKey[key(item)] == nil { byKey[key(item)] = item }
        return directoryOrder(items.map(key)).compactMap { byKey[$0] }
    }
}
