/// Finding tiers. A hit is extracted or anomalous content. Info is a standard part of the format.
///
/// `HuntResult.status()` counts hits only, so a clean JFIF JPEG or a PDF with an ordinary Info
/// dictionary reports `empty`. A finding that carries a flag is always a hit. Info findings stay
/// in the list so nothing is hidden from a reader. Port of `veilscan.hunt.tiers`.
public enum HuntTiers {
    /// JPEG APPn payload prefixes written by ordinary encoders and editors.
    public static let jpegStandardSegments: [(prefix: [UInt8], label: String)] = [
        (Array("JFIF".utf8) + [0], "JFIF"),
        (Array("JFXX".utf8) + [0], "JFXX"),
        (Array("Exif".utf8) + [0, 0], "Exif"),
        (Array("http://ns.adobe.com/xap/1.0/".utf8) + [0], "XMP"),
        (Array("http://ns.adobe.com/xmp/extension/".utf8) + [0], "XMP extension"),
        (Array("ICC_PROFILE".utf8) + [0], "ICC profile"),
        (Array("MPF".utf8) + [0], "MPF"),
        (Array("Photoshop 3.0".utf8) + [0], "Photoshop IRB"),
        (Array("Adobe".utf8), "Adobe"),
        (Array("Ducky".utf8), "Ducky"),
    ]

    /// PNG ancillary chunks with a registered meaning that carry no free text.
    public static let pngStandardChunks: Set<String> = [
        "acTL", "fcTL", "fdAT", "eXIf", "sPLT", "hIST", "oFFs", "pCAL", "sCAL", "sTER", "cICP", "mDCV", "cLLI",
        "vpAg", "caNv", "orNT", "iDOT",
    ]

    /// PNG text keywords that encoders write on their own.
    public static let pngStandardTextKeys: Set<String> = [
        "software", "creation time", "date:create", "date:modify", "date:timestamp", "xml:com.adobe.xmp",
    ]

    /// Comments an editor adds without being asked.
    public static let pngStockComments: Set<String> = ["created with gimp", "created with the gimp"]

    /// EXIF tags a camera or encoder fills in. Comment-like tags are not here.
    public static let exifStandardTags: Set<String> = [
        "Make", "Model", "Software", "DateTime", "DateTimeOriginal", "DateTimeDigitized", "OffsetTime",
        "OffsetTimeOriginal", "OffsetTimeDigitized", "SubsecTime", "SubsecTimeOriginal", "SubsecTimeDigitized",
        "ExifVersion", "FlashPixVersion", "ComponentsConfiguration", "LensMake", "LensModel", "LensSpecification",
        "BodySerialNumber", "LensSerialNumber", "HostComputer", "GPSVersionID", "GPSLatitudeRef", "GPSLongitudeRef",
        "GPSAltitudeRef", "GPSDateStamp", "GPSMapDatum", "InteroperabilityIndex", "InteroperabilityVersion",
        "SceneType", "FileSource",
    ]

    /// RIFF LIST/INFO fields written by encoders.
    public static let riffStandardInfo: Set<String> = ["ISFT", "ICRD", "IDPI", "IDIM", "ISRF", "IMED", "ITCH", "IENG"]

    /// White text is ordinary on a dark header, so it is listed and is a hit only with a flag.
    public static let pdfStandardMethods: Set<String> = ["structure", "info", "image", "uri", "white-text"]

    public static func jpegSegmentLabel(_ payload: [UInt8]) -> String? {
        for (prefix, label) in jpegStandardSegments where payload.starts(withBytes: prefix) {
            return label
        }
        return nil
    }

    /// ImageMagick "Raw profile type ..." text: a name line, a byte count, then hex.
    /// Full match of `\s*[A-Za-z0-9 ._-]{1,32}\s+\d{1,10}\s+[0-9A-Fa-f\s]*`.
    public static func isRawProfile(_ text: String) -> Bool {
        let s = Array(text.unicodeScalars)
        let n = s.count
        func nameChar(_ u: Unicode.Scalar) -> Bool {
            switch u.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x20, 0x2E, 0x5F, 0x2D: return true
            default: return false
            }
        }
        func hexOrSpace(_ u: Unicode.Scalar) -> Bool {
            switch u.value {
            case 0x30...0x39, 0x41...0x46, 0x61...0x66: return true
            default: return PyChar.isSpace(u)
            }
        }
        // Index of the first scalar that breaks the hex-or-space tail, scanning from the end.
        var tailStart = n
        while tailStart > 0 && hexOrSpace(s[tailStart - 1]) { tailStart -= 1 }
        // `\s+\d{1,10}\s+[0-9A-Fa-f\s]*` to the end, starting at q. A space cannot be a digit, so
        // each run is taken whole.
        func rest(_ q: Int) -> Bool {
            var p = q
            while p < n && PyChar.isSpace(s[p]) { p += 1 }
            if p == q { return false }
            let digits = p
            while p < n && PyChar.isDecimal(s[p]) { p += 1 }
            let count = p - digits
            if count < 1 || count > 10 { return false }
            return p < n && PyChar.isSpace(s[p]) && p >= tailStart
        }
        var lead = 0
        while lead < n && PyChar.isSpace(s[lead]) { lead += 1 }
        var a = lead
        while a >= 0 {
            var len = 0
            while len < 32 && a + len < n && nameChar(s[a + len]) {
                len += 1
                if rest(a + len) { return true }
            }
            a -= 1
        }
        return false
    }

    /// Python `float(text)` accepts the text: decimal or exponent form, `inf`, `nan`, single underscores
    /// between digits, and any Unicode decimal digit.
    static func parsesAsFloat(_ text: String) -> Bool {
        var s: [UInt8] = []
        for u in text.pyStrip().unicodeScalars {
            if u.value < 0x80 {
                s.append(UInt8(u.value))
            } else if PyChar.isDecimal(u) {
                s.append(0x30)
            } else {
                return false
            }
        }
        var i = 0
        let n = s.count
        if i < n && (s[i] == 0x2B || s[i] == 0x2D) { i += 1 }
        let word = String(decoding: s[i...], as: UTF8.self).lowercased()
        if word == "inf" || word == "infinity" || word == "nan" { return true }
        func digits() -> Bool {
            // digit (["_"] digit)*
            guard i < n, s[i] >= 0x30, s[i] <= 0x39 else { return false }
            i += 1
            while i < n {
                if s[i] >= 0x30 && s[i] <= 0x39 {
                    i += 1
                } else if s[i] == 0x5F && i + 1 < n && s[i + 1] >= 0x30 && s[i + 1] <= 0x39 {
                    i += 2
                } else {
                    break
                }
            }
            return true
        }
        let whole = digits()
        var frac = false
        if i < n && s[i] == 0x2E {
            i += 1
            frac = digits()
        }
        if !whole && !frac { return false }
        if i < n && (s[i] == 0x65 || s[i] == 0x45) {
            i += 1
            if i < n && (s[i] == 0x2B || s[i] == 0x2D) { i += 1 }
            if !digits() { return false }
        }
        return i == n
    }

    public static func exifTagIsStandard(_ name: String, _ text: String) -> Bool {
        if exifStandardTags.contains(name) { return true }
        let stripped = text.pyStrip()
        // Nothing to read: blank, or a control byte from a binary tag.
        if !stripped.unicodeScalars.contains(where: { PyChar.isAlnum($0) }) { return true }
        return parsesAsFloat(stripped)
    }

    /// Python truth value of `extra.get(key)`.
    static func truthy(_ value: JSONValue?) -> Bool {
        guard let value else { return false }
        switch value {
        case .null: return false
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .double(let d): return d != 0
        case .string(let s): return !s.isEmpty
        case .array(let a): return !a.isEmpty
        case .object(let o): return !o.isEmpty
        }
    }

    /// Tier for a finding that did not set one.
    public static func classify(_ finding: HuntFinding) -> String {
        if finding.flagHit { return HuntSchema.tierHit }
        if truthy(finding.extra["standard"]) { return HuntSchema.tierInfo }
        let family = finding.family
        let method = finding.method
        if family == "pdf" && pdfStandardMethods.contains(method) { return HuntSchema.tierInfo }
        if family == "audio" && method.hasPrefix("info:") && riffStandardInfo.contains(String(method.dropFirst(5))) {
            return HuntSchema.tierInfo
        }
        if family == "archive" { return HuntSchema.tierInfo }
        if family == "qr" && method == "visible" && finding.depth == 0 { return HuntSchema.tierInfo }
        return HuntSchema.tierHit
    }
}
