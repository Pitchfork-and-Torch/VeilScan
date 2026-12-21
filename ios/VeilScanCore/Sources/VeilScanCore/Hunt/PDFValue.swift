// PDF object model for the hunt. Port of the dynamic values of `veilscan.hunt.pdf`.

/// A Python `int`. PDF numbers have no size limit, so a value that does not fit in `Int`
/// keeps its sign and decimal digits. Equality and hashing then match Python's.
struct PDFInt: Hashable, CustomStringConvertible, Sendable {
    /// The value when it fits in `Int`; zero otherwise.
    let small: Int
    /// Python `str(value)` when the value does not fit in `Int`.
    let big: String?

    /// `sys.get_int_max_str_digits()`: `int()` raises ValueError on a longer digit string.
    static let maxDigits = 4300

    init(_ value: Int) {
        small = value
        big = nil
    }

    private init(big: String) {
        small = 0
        self.big = big
    }

    /// Python `int(text)` for `[+-]?[0-9]+` held in `bytes[from..<to]`.
    /// Nil where Python raises ValueError: no digits, or more than 4300 of them.
    static func parse(_ bytes: [UInt8], _ from: Int, _ to: Int) -> PDFInt? {
        var i = from
        if i >= to || to > bytes.count || from < 0 { return nil }
        var negative = false
        if bytes[i] == 0x2B || bytes[i] == 0x2D {
            negative = bytes[i] == 0x2D
            i += 1
        }
        let digits = to - i
        if digits <= 0 || digits > maxDigits { return nil }
        while i < to - 1 && bytes[i] == 0x30 { i += 1 }
        var magnitude: UInt64 = 0
        var overflow = false
        var j = i
        while j < to {
            let c = bytes[j]
            if c < 0x30 || c > 0x39 { return nil }
            let (m, o1) = magnitude.multipliedReportingOverflow(by: 10)
            let (s, o2) = m.addingReportingOverflow(UInt64(c - 0x30))
            if o1 || o2 {
                overflow = true
                break
            }
            magnitude = s
            j += 1
        }
        if !overflow {
            if negative {
                if magnitude <= UInt64(Int.max) { return PDFInt(-Int(magnitude)) }
                if magnitude == UInt64(Int.max) + 1 { return PDFInt(Int.min) }
            } else if magnitude <= UInt64(Int.max) {
                return PDFInt(Int(magnitude))
            }
        }
        var text = negative ? "-" : ""
        text += String(decoding: bytes[i..<to], as: UTF8.self)
        return PDFInt(big: text)
    }

    /// Python `int(x)` for a finite float with no fractional part.
    static func fromIntegral(_ x: Double) -> PDFInt {
        if let exact = Int(exactly: x) { return PDFInt(exact) }
        // |x| >= 2^63 here, so x = mantissa * 2^shift with shift > 0.
        let mantissa = x.significandBitPattern | (1 << 52)
        let shift = Int(x.exponent) - 52
        var digits: [UInt8] = []
        var m = mantissa
        while m > 0 {
            digits.append(UInt8(m % 10))
            m /= 10
        }
        if shift > 0 {
            for _ in 0..<shift {
                var carry: UInt8 = 0
                var k = 0
                while k < digits.count {
                    let v = digits[k] * 2 + carry
                    digits[k] = v % 10
                    carry = v / 10
                    k += 1
                }
                if carry > 0 { digits.append(carry) }
            }
        }
        var text = x < 0 ? "-" : ""
        for d in digits.reversed() { text.unicodeScalars.append(Unicode.Scalar(0x30 + d)) }
        return PDFInt(big: text)
    }

    var description: String { big ?? String(small) }

    var isNegative: Bool {
        if let big { return big.hasPrefix("-") }
        return small < 0
    }

    var isZero: Bool { big == nil && small == 0 }

    /// The value when it fits in `Int`.
    var intValue: Int? { big == nil ? small : nil }

    /// `self + k` for a non-negative `self` and `k >= 0`.
    func adding(_ k: Int) -> PDFInt {
        if big == nil {
            let (sum, overflow) = small.addingReportingOverflow(k)
            if !overflow { return PDFInt(sum) }
        }
        var digits = Array(description.utf8.reversed()).map { $0 &- 0x30 }
        var carry = k
        var i = 0
        while carry > 0 {
            if i == digits.count { digits.append(0) }
            let v = Int(digits[i]) + carry % 10
            digits[i] = UInt8(v % 10)
            carry = carry / 10 + v / 10
            i += 1
        }
        var text = ""
        for d in digits.reversed() { text.unicodeScalars.append(Unicode.Scalar(0x30 + d)) }
        return PDFInt(big: text)
    }
}

/// A parsed PDF value. `Name` and `PdfStr` keep their raw bytes: a name is the Latin-1
/// image of its bytes, and a string is decoded on demand by `PDFText.decode`.
enum PDFValue: Sendable {
    case null
    case bool(Bool)
    case int(PDFInt)
    case real(Double)
    case name([UInt8])
    case string([UInt8])
    case ref(PDFInt, PDFInt)
    case array([PDFValue])
    case dict(PDFDict)

    var dictValue: PDFDict? {
        if case .dict(let d) = self { return d }
        return nil
    }

    var arrayValue: [PDFValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var nameValue: [UInt8]? {
        if case .name(let n) = self { return n }
        return nil
    }

    /// `isinstance(v, Name) and str(v) == name`.
    func isName(_ name: [UInt8]) -> Bool {
        if case .name(let n) = self { return n == name }
        return false
    }

    /// Python truth value, as `a or b` reads it.
    var isTruthy: Bool {
        switch self {
        case .null: return false
        case .bool(let b): return b
        case .int(let i): return !i.isZero
        case .real(let x): return x != 0
        case .name(let n): return !n.isEmpty
        case .string(let raw): return !PDFText.decodesToEmpty(raw)
        case .ref: return true
        case .array(let a): return !a.isEmpty
        case .dict(let d): return !d.isEmpty
        }
    }

    /// `_as_int`: an int, or a float with no fractional part.
    var asInt: PDFInt? {
        switch self {
        case .int(let i): return i
        case .real(let x):
            if x.isFinite && x.rounded(.towardZero) == x { return PDFInt.fromIntegral(x) }
            return nil
        default: return nil
        }
    }
}

/// A PDF dictionary in insertion order. A repeated key keeps its first position and
/// takes the last value, as a Python dict does.
struct PDFDict: Sendable {
    private(set) var keys: [[UInt8]] = []
    private(set) var values: [PDFValue] = []
    private var index: [[UInt8]: Int] = [:]

    // Small dictionaries are searched in place; a hash index is built past this size.
    private static let linearLimit = 12

    var isEmpty: Bool { keys.isEmpty }
    var count: Int { keys.count }

    private func position(_ key: [UInt8]) -> Int? {
        if keys.count > PDFDict.linearLimit { return index[key] }
        var i = 0
        while i < keys.count {
            if keys[i] == key { return i }
            i += 1
        }
        return nil
    }

    mutating func set(_ key: [UInt8], _ value: PDFValue) {
        if let at = position(key) {
            values[at] = value
            return
        }
        keys.append(key)
        values.append(value)
        if keys.count == PDFDict.linearLimit + 1 {
            for (i, k) in keys.enumerated() { index[k] = i }
        } else if keys.count > PDFDict.linearLimit + 1 {
            index[key] = keys.count - 1
        }
    }

    subscript(key: [UInt8]) -> PDFValue? {
        guard let at = position(key) else { return nil }
        return values[at]
    }

    func has(_ key: [UInt8]) -> Bool {
        position(key) != nil
    }

    /// `d.get(a) or d.get(b)`: the first value when it is truthy, else the second.
    func firstTruthy(_ a: [UInt8], _ b: [UInt8]) -> PDFValue? {
        if let v = self[a], v.isTruthy { return v }
        return self[b]
    }
}

/// `PdfObj`. The stream payload is a byte range of the file, so a large stream is not copied
/// until it is decoded.
struct PDFObject: Sendable {
    var num: PDFInt
    var gen: PDFInt
    var offset: Int
    var value: PDFValue
    var stream: Range<Int>?
}

/// Dictionary keys and names the hunt reads.
enum PDFKey {
    static let aa = Array("AA".utf8)
    static let bitsPerComponent = Array("BitsPerComponent".utf8)
    static let colorSpace = Array("ColorSpace".utf8)
    static let columns = Array("Columns".utf8)
    static let contents = Array("Contents".utf8)
    static let decodeParms = Array("DecodeParms".utf8)
    static let dp = Array("DP".utf8)
    static let ef = Array("EF".utf8)
    static let encrypt = Array("Encrypt".utf8)
    static let f = Array("F".utf8)
    static let filter = Array("Filter".utf8)
    static let first = Array("First".utf8)
    static let height = Array("Height".utf8)
    static let index = Array("Index".utf8)
    static let info = Array("Info".utf8)
    static let javaScript = Array("JavaScript".utf8)
    static let js = Array("JS".utf8)
    static let length = Array("Length".utf8)
    static let n = Array("N".utf8)
    static let openAction = Array("OpenAction".utf8)
    static let predictor = Array("Predictor".utf8)
    static let s = Array("S".utf8)
    static let size = Array("Size".utf8)
    static let subtype = Array("Subtype".utf8)
    static let type = Array("Type".utf8)
    static let uf = Array("UF".utf8)
    static let uri = Array("URI".utf8)
    static let w = Array("W".utf8)
    static let width = Array("Width".utf8)
}

enum PDFName {
    static let asciiHexDecode = Array("ASCIIHexDecode".utf8)
    static let ascii85Decode = Array("ASCII85Decode".utf8)
    static let calGray = Array("CalGray".utf8)
    static let calRGB = Array("CalRGB".utf8)
    static let dctDecode = Array("DCTDecode".utf8)
    static let deviceGray = Array("DeviceGray".utf8)
    static let deviceRGB = Array("DeviceRGB".utf8)
    static let embeddedFile = Array("EmbeddedFile".utf8)
    static let flateDecode = Array("FlateDecode".utf8)
    static let image = Array("Image".utf8)
    static let jpxDecode = Array("JPXDecode".utf8)
    static let launch = Array("Launch".utf8)
    static let metadata = Array("Metadata".utf8)
    static let objStm = Array("ObjStm".utf8)
    static let uri = Array("URI".utf8)
    static let xml = Array("XML".utf8)
    static let xref = Array("XRef".utf8)
}

/// Text of a PDF string. Port of `_decode_text`.
enum PDFText {
    /// UTF-16 with a byte-order mark, else one character per byte.
    static func decode(_ raw: [UInt8]) -> String {
        if raw.count >= 2 && raw[0] == 0xFE && raw[1] == 0xFF { return utf16(raw, from: 2, bigEndian: true) }
        if raw.count >= 2 && raw[0] == 0xFF && raw[1] == 0xFE { return utf16(raw, from: 2, bigEndian: false) }
        return raw.latin1String()
    }

    /// True when `decode(raw)` is the empty string.
    static func decodesToEmpty(_ raw: [UInt8]) -> Bool {
        if raw.isEmpty { return true }
        if raw.count == 2 {
            return (raw[0] == 0xFE && raw[1] == 0xFF) || (raw[0] == 0xFF && raw[1] == 0xFE)
        }
        return false
    }

    /// Python `bytes.decode("utf-16-be" or "utf-16-le", "replace")`.
    ///
    /// CPython replaces a lone low surrogate, and a high surrogate that no low surrogate
    /// follows, with one U+FFFD each. A high surrogate cut off by the end of the data, and an
    /// odd trailing byte, also give one U+FFFD.
    static func utf16(_ raw: [UInt8], from start: Int, bigEndian: Bool) -> String {
        var out = String.UnicodeScalarView()
        let n = raw.count
        var i = start
        let replacement = Unicode.Scalar(0xFFFD as UInt32)!
        func unit(_ at: Int) -> UInt32 {
            bigEndian ? (UInt32(raw[at]) << 8) | UInt32(raw[at + 1]) : UInt32(raw[at]) | (UInt32(raw[at + 1]) << 8)
        }
        while i < n {
            if i + 1 >= n {
                out.append(replacement)
                break
            }
            let u = unit(i)
            if u < 0xD800 || u > 0xDFFF {
                out.append(Unicode.Scalar(u) ?? replacement)
                i += 2
                continue
            }
            if u >= 0xDC00 {
                out.append(replacement)
                i += 2
                continue
            }
            if i + 3 >= n {
                // The error covers the rest of the data, so decoding ends here.
                out.append(replacement)
                break
            }
            let low = unit(i + 2)
            if low >= 0xDC00 && low <= 0xDFFF {
                let scalar = 0x10000 + ((u - 0xD800) << 10) + (low - 0xDC00)
                out.append(Unicode.Scalar(scalar) ?? replacement)
                i += 4
            } else {
                out.append(replacement)
                i += 2
            }
        }
        return String(out)
    }
}

extension String {
    /// Identity of a Python `str` in a set: the code points, not Unicode canonical equivalence.
    var pyKey: [UInt8] { Array(utf8) }
}
