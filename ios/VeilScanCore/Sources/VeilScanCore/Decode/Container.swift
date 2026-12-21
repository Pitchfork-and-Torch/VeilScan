// Port of `veilscan.decode.container`: file kind by signature.

/// File kinds and the keyless text a container carries outside its pixels.
public enum Container {
    /// A keyless message is short. A text chunk that inflates past this is not read.
    public static let maxTextInflate = 1 << 20

    public static let preferredKeys: Set<String> = [
        "comment", "description", "watermark", "message", "text", "usercomment", "imagedescription",
        "copyright", "xpcomment", "artist", "flag", "hint", "secret", "payload", "hidden", "note", "key",
    ]

    public static let skipKeys: Set<String> = [
        "software", "signature", "creation time", "interlace", "color type", "gamma", "chromaticity",
        "pixels per unit, x axis", "pixels per unit, y axis", "pixel units", "srgb",
    ]

    public static let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    public static let jpegMagic: [UInt8] = [0xFF, 0xD8]

    public static let lossyNotes =
        "JPEG spatial LSB is not a v1 path. Comments and EXIF can still print. "
        + "Spatial LSB usually dies after JPEG."

    public static let archiveKinds: Set<String> = ["zip", "gzip", "bzip2", "xz", "tar"]

    /// Kinds that scan and decode refuse with a pointer to hunt. They are not images.
    public static let huntOnlyKinds: [String: String] = [
        "pdf": "PDF",
        "mp3": "MP3",
        "flac": "FLAC",
        "wav": "WAV",
        "zip": "ZIP",
        "gzip": "gzip",
        "bzip2": "bzip2",
        "xz": "xz",
        "tar": "tar",
    ]

    /// Keys of `huntOnlyKinds` in the order the reference table declares them.
    public static let huntOnlyKindOrder: [String] = [
        "pdf", "mp3", "flac", "wav", "zip", "gzip", "bzip2", "xz", "tar",
    ]

    // MARK: - MP3 frame header

    private static func mp3SampleRates(_ version: Int) -> [Int]? {
        switch version {
        case 3: return [44100, 48000, 32000]
        case 2: return [22050, 24000, 16000]
        case 0: return [11025, 12000, 8000]
        default: return nil
        }
    }

    private static let mp3BitratesV1L1 = [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448, 0]
    private static let mp3BitratesV1L2 = [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 0]
    private static let mp3BitratesV1L3 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
    private static let mp3BitratesV2L1 = [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256, 0]
    private static let mp3BitratesV2L23 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]

    /// Bitrate table for the header's version and layer fields (layer field 3 is Layer I).
    private static func mp3Bitrates(version: Int, layer: Int) -> [Int]? {
        switch (version, layer) {
        case (3, 3): return mp3BitratesV1L1
        case (3, 2): return mp3BitratesV1L2
        case (3, 1): return mp3BitratesV1L3
        case (2, 3), (0, 3): return mp3BitratesV2L1
        case (2, 2), (2, 1), (0, 2), (0, 1): return mp3BitratesV2L23
        default: return nil
        }
    }

    /// Length in bytes of the MPEG audio frame whose header starts at `off`, or 0 when there is none.
    static func mp3FrameLength(_ data: [UInt8], _ off: Int) -> Int {
        if off < 0 || off + 4 > data.count || data[off] != 0xFF || (data[off + 1] & 0xE0) != 0xE0 {
            return 0
        }
        let version = Int(data[off + 1] >> 3) & 0x3
        let layer = Int(data[off + 1] >> 1) & 0x3
        let bitrateIndex = Int(data[off + 2] >> 4) & 0xF
        let rateIndex = Int(data[off + 2] >> 2) & 0x3
        if version == 1 || layer == 0 || bitrateIndex == 0 || bitrateIndex == 15 || rateIndex == 3 {
            return 0
        }
        guard let bitrates = mp3Bitrates(version: version, layer: layer),
            let rates = mp3SampleRates(version)
        else { return 0 }
        let bitrate = bitrates[bitrateIndex] * 1000
        let sampleRate = rates[rateIndex]
        if bitrate <= 0 || sampleRate <= 0 { return 0 }
        let padding = Double((data[off + 2] >> 1) & 1)
        // The reference divides in floating point and truncates after adding the padding bit.
        if layer == 3 {
            return Int(Double(12 * bitrate) / Double(sampleRate) + padding) * 4
        }
        let scale = version == 3 ? 144 : 72
        return Int(Double(scale * bitrate) / Double(sampleRate) + padding)
    }

    /// An ID3v2 tag with a valid size field, or two consecutive MPEG audio frame headers.
    public static func looksLikeMP3(_ data: [UInt8]) -> Bool {
        if data.count >= 10 && data[0] == 0x49 && data[1] == 0x44 && data[2] == 0x33
            && (data[3] == 2 || data[3] == 3 || data[3] == 4) && data[4] == 0
        {
            for i in 6..<10 where data[i] & 0x80 != 0 { return false }
            return true
        }
        let span = mp3FrameLength(data, 0)
        if span < 4 || span + 4 > data.count { return false }
        return mp3FrameLength(data, span) >= 4
    }

    // MARK: - Kind

    /// zip, gzip, bzip2, xz, or tar by header. Hunt opens these. Scan and decode do not.
    public static func sniffArchive(_ data: [UInt8]) -> String? {
        if data.starts(withBytes: [0x50, 0x4B, 0x03, 0x04]) || data.starts(withBytes: [0x50, 0x4B, 0x05, 0x06]) {
            return "zip"
        }
        if data.starts(withBytes: [0x1F, 0x8B, 0x08]) { return "gzip" }
        if data.starts(withBytes: [0x42, 0x5A, 0x68]) && data.count >= 10 && data[3] >= 0x31 && data[3] <= 0x39
            && data.hasBytes([0x31, 0x41, 0x59, 0x26, 0x53, 0x59], at: 4)
        {
            return "bzip2"
        }
        if data.starts(withBytes: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return "xz" }
        if data.hasBytes([0x75, 0x73, 0x74, 0x61, 0x72], at: 257) { return "tar" }
        return nil
    }

    /// Kind name for the file signature: an image format, a hunt-only kind, or "unknown".
    public static func sniffKind(_ data: [UInt8]) -> String {
        if data.starts(withBytes: [0x25, 0x50, 0x44, 0x46, 0x2D]) { return "pdf" }
        if data.starts(withBytes: pngMagic) { return "png" }
        if data.starts(withBytes: jpegMagic) { return "jpeg" }
        if data.starts(withBytes: [0x42, 0x4D]) { return "bmp" }
        if data.starts(withBytes: Array("GIF87a".utf8)) || data.starts(withBytes: Array("GIF89a".utf8)) {
            return "gif"
        }
        if data.starts(withBytes: [0x52, 0x49, 0x46, 0x46]) && data.count >= 12 {
            if data.hasBytes([0x57, 0x45, 0x42, 0x50], at: 8) { return "webp" }
            if data.hasBytes([0x57, 0x41, 0x56, 0x45], at: 8) { return "wav" }
        }
        if data.starts(withBytes: [0x49, 0x49, 0x2A, 0x00]) || data.starts(withBytes: [0x4D, 0x4D, 0x00, 0x2A])
            || data.starts(withBytes: [0x49, 0x49, 0x2B, 0x00])
        {
            return "tiff"
        }
        if data.starts(withBytes: [0x66, 0x4C, 0x61, 0x43]) { return "flac" }
        if let archive = sniffArchive(data) { return archive }
        if looksLikeMP3(data) { return "mp3" }
        return "unknown"
    }

    /// Lossless kinds whose stored samples are the decoded samples, so a sequential LSB walk is meaningful.
    public static func lsbSafeKind(_ kind: String) -> Bool {
        kind == "png" || kind == "bmp" || kind == "tiff"
    }
}

// MARK: - Container text

/// Text found in a container slot: `layout` names the slot, `key` is its key or marker.
public struct ContainerText: Equatable, Sendable {
    public var layout: String
    public var key: String
    public var text: String

    public init(layout: String, key: String, text: String) {
        self.layout = layout
        self.key = key
        self.text = text
    }
}

extension Container {
    /// PNG text chunks, the JPEG comment, and EXIF comment fields, in that order.
    public static func containerCandidates(_ data: [UInt8]) -> [ContainerText] {
        let kind = sniffKind(data)
        var found: [ContainerText] = []
        if kind == "png" { found.append(contentsOf: pngText(data)) }
        if kind == "jpeg" { found.append(contentsOf: jpegComments(data)) }
        found.append(contentsOf: exifText(data))
        return found
    }

    /// Strict UTF-8 when the bytes allow it, Latin-1 otherwise; surrounding whitespace removed.
    public static func latinOrUTF8(_ raw: [UInt8]) -> String {
        if raw.isEmpty { return "" }
        let valid = raw.withUnsafeBufferPointer { Score.isValidUTF8($0) }
        return (valid ? String(decoding: raw, as: UTF8.self) : raw.latin1String()).pyStrip()
    }

    /// True for a key that names a human comment slot. Technical keys are skipped.
    public static func keepKey(_ name: String) -> Bool {
        let key = name.pyStrip().lowercased()
        if skipKeys.contains(key) { return false }
        if preferredKeys.contains(key) { return true }
        // Unknown keys: keep if they look like a human comment slot.
        let bytes = Array(key.utf8)
        for part in ["comment", "descript", "message", "watermark", "title", "flag", "secret", "hint"]
        where bytes.contains(bytes: Array(part.utf8)) {
            return true
        }
        return false
    }

    /// tEXt, zTXt, and iTXt chunks before IEND whose key passes `keepKey`. A compressed
    /// chunk that inflates past `maxTextInflate` is not read.
    public static func pngText(_ data: [UInt8]) -> [ContainerText] {
        var out: [ContainerText] = []
        guard data.starts(withBytes: pngMagic) else { return out }
        let n = data.count
        var pos = 8
        while pos + 8 <= n {
            let length = data.u32be(pos)
            let type = (data[pos + 4], data[pos + 5], data[pos + 6], data[pos + 7])
            let start = pos + 8
            let end = start + length
            if end + 4 > n { break }
            pos = end + 4
            if type == (0x49, 0x45, 0x4E, 0x44) { break }  // IEND
            if type == (0x74, 0x45, 0x58, 0x74) {  // tEXt
                let nul = data.find([0], from: start, to: end)
                let keyEnd = nul < 0 ? end : nul
                let value = nul < 0 ? [] : Array(data[nul + 1..<end])
                let text = latinOrUTF8(value)
                let label = Array(data[start..<keyEnd]).latin1String()
                if !text.isEmpty && keepKey(label) {
                    out.append(ContainerText(layout: "png-tEXt:\(label)", key: label, text: text))
                }
            } else if type == (0x7A, 0x54, 0x58, 0x74) {  // zTXt
                let nul = data.find([0], from: start, to: end)
                if nul < 0 || nul + 1 >= end { continue }
                if data[nul + 1] != 0 { continue }
                let (inflated, _) = inflateCapped(Array(data[nul + 2..<end]), limit: maxTextInflate)
                guard let inflated else { continue }
                let text = latinOrUTF8(inflated)
                let label = Array(data[start..<nul]).latin1String()
                if !text.isEmpty && keepKey(label) {
                    out.append(ContainerText(layout: "png-zTXt:\(label)", key: label, text: text))
                }
            } else if type == (0x69, 0x54, 0x58, 0x74) {  // iTXt
                if let (label, text) = parseITXt(data, start, end), !text.isEmpty, keepKey(label) {
                    out.append(ContainerText(layout: "png-iTXt:\(label)", key: label, text: text))
                }
            }
        }
        return out
    }

    /// Key and text of an iTXt chunk body: keyword, flag, method, language, translated keyword, text.
    private static func parseITXt(_ data: [UInt8], _ start: Int, _ end: Int) -> (String, String)? {
        let keyEnd = data.find([0], from: start, to: end)
        if keyEnd < 0 || end - (keyEnd + 1) < 2 { return nil }
        let flag = data[keyEnd + 1]
        let method = data[keyEnd + 2]
        let langEnd = data.find([0], from: keyEnd + 3, to: end)
        if langEnd < 0 { return nil }
        let transEnd = data.find([0], from: langEnd + 1, to: end)
        if transEnd < 0 { return nil }
        var payload = Array(data[transEnd + 1..<end])
        if flag == 1 {
            if method != 0 { return nil }
            guard let inflated = inflateCapped(payload, limit: maxTextInflate).output else { return nil }
            payload = inflated
        }
        let text = payload.utf8Lossy().pyStrip()
        let label = Array(data[start..<keyEnd]).latin1String()
        return (label, text)
    }

    /// COM segments before the first scan.
    public static func jpegComments(_ data: [UInt8]) -> [ContainerText] {
        var out: [ContainerText] = []
        guard data.starts(withBytes: jpegMagic) else { return out }
        let n = data.count
        var i = 2
        while i + 1 < n {
            if data[i] != 0xFF {
                i += 1
                continue
            }
            while i < n && data[i] == 0xFF { i += 1 }
            if i >= n { break }
            let marker = data[i]
            i += 1
            if marker == 0x00 || marker == 0x01 || marker == 0xD8 || marker == 0xD9
                || (marker >= 0xD0 && marker <= 0xD7)
            {
                continue
            }
            if i + 2 > n { break }
            let segLength = data.u16be(i)
            if segLength < 2 || i + segLength > n { break }
            let payload = Array(data[i + 2..<i + segLength])
            i += segLength
            if marker == 0xFE {
                let text = latinOrUTF8(payload).pyStrip("\u{0}").pyStrip()
                if !text.isEmpty { out.append(ContainerText(layout: "jpeg-COM", key: "COM", text: text)) }
            }
            if marker == 0xDA { break }
        }
        return out
    }
}

// MARK: - EXIF

extension Container {
    /// EXIF comment fields of IFD0 and the Exif IFD whose tag name passes `keepKey`.
    public static func exifText(_ data: [UInt8]) -> [ContainerText] {
        guard let exif = PillowExif.read(data) else { return [] }
        var out: [ContainerText] = []
        for entry in exif.ifd0 + exif.exifIFD {
            let name = PillowExif.tagNames[entry.tag] ?? String(entry.tag)
            if !keepKey(name) { continue }
            let text = exifValueToText(entry.value)
            if !text.isEmpty { out.append(ContainerText(layout: "exif:\(name)", key: name, text: text)) }
        }
        return out
    }

    /// Text of an EXIF value: bytes lose a UserComment charset prefix, strings are stripped,
    /// and numbers give no text.
    static func exifValueToText(_ value: ExifValue) -> String {
        switch value {
        case .bytes(var raw):
            if raw.starts(withBytes: Array("ASCII\u{0}\u{0}\u{0}".utf8)) {
                raw.removeFirst(8)
            } else if raw.starts(withBytes: Array("UNICODE\u{0}".utf8)) {
                return utf16Native(Array(raw.dropFirst(8))).pyStrip("\u{0}").pyStrip()
            }
            return latinOrUTF8(raw).pyStrip("\u{0}").pyStrip()
        case .string(let s):
            return s.pyStrip()
        case .int, .double, .other:
            return ""
        }
    }

    /// Python `bytes.decode("utf-16", "replace")`: a leading byte-order mark picks the order,
    /// otherwise the native little-endian order; a lone surrogate or a trailing odd byte
    /// becomes U+FFFD.
    static func utf16Native(_ raw: [UInt8]) -> String {
        var big = false
        var i = 0
        if raw.count >= 2 {
            if raw[0] == 0xFF && raw[1] == 0xFE {
                i = 2
            } else if raw[0] == 0xFE && raw[1] == 0xFF {
                big = true
                i = 2
            }
        }
        var scalars = String.UnicodeScalarView()
        while i < raw.count {
            if i + 1 >= raw.count {
                scalars.append("\u{FFFD}")
                break
            }
            let unit = big ? Int(raw[i]) << 8 | Int(raw[i + 1]) : Int(raw[i + 1]) << 8 | Int(raw[i])
            i += 2
            if unit >= 0xD800 && unit < 0xDC00 {
                if i + 1 < raw.count {
                    let low = big ? Int(raw[i]) << 8 | Int(raw[i + 1]) : Int(raw[i + 1]) << 8 | Int(raw[i])
                    if low >= 0xDC00 && low < 0xE000 {
                        i += 2
                        scalars.append(Unicode.Scalar(0x10000 + (unit - 0xD800) << 10 + (low - 0xDC00))!)
                        continue
                    }
                }
                scalars.append("\u{FFFD}")
            } else if unit >= 0xDC00 && unit < 0xE000 {
                scalars.append("\u{FFFD}")
            } else {
                scalars.append(Unicode.Scalar(unit)!)
            }
        }
        return String(scalars)
    }
}

// MARK: - Pixels

extension Container {
    /// Pixels for the LSB walk without flattening alpha onto white: 3 channels, or 4 when
    /// the file carries alpha. `pixels` is nil when the file does not decode; the note says why.
    public static func loadRawRGB(_ data: [UInt8]) -> (pixels: Raster?, kind: String, notes: [String]) {
        var notes: [String] = []
        let kind = sniffKind(data)
        var image: DecodedImage
        do {
            image = try ImageCodec.decode(data)
        } catch {
            return (nil, kind, ["pixel load failed: \(error)"])
        }
        // `ImageOps.exif_transpose`: the orientation Pillow's getexif reports, 1 when absent.
        var orientation = 1
        if let entry = PillowExif.read(data)?.ifd0.first(where: { $0.tag == 274 }) {
            switch entry.value {
            case .int(let v): orientation = v
            case .double(let x): orientation = Int(x)
            default: break
            }
        }
        image = image.exifTransposed(orientation)
        let raster: Raster
        switch image.mode {
        case "P":
            notes.append("Paletted image: expanded to RGBA. LSB of the file palette is not this array.")
            raster = image.rgba()
        case "LA":
            raster = image.rgba()
        case "L":
            raster = image.rgb()
        case "CMYK":
            notes.append("CMYK converted to RGB. LSB of the file is not this array.")
            raster = image.rgb()
        case "RGB":
            raster = image.rgb()
        case "RGBA":
            raster = image.rgba()
        default:
            raster = image.rgb()
            notes.append("Converted mode to RGB for LSB walk.")
        }
        return (raster, kind, notes)
    }
}
