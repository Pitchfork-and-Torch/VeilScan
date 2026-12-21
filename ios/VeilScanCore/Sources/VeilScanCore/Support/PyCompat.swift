import Foundation

/// Number formatting that matches the reference engine's Python output.
public enum PyFormat {
    /// Python `round(x, digits)`: correct rounding of the exact binary value.
    public static func round(_ x: Double, _ digits: Int) -> Double {
        if !x.isFinite { return x }
        return Double(String(format: "%.\(digits)f", x)) ?? x
    }

    /// Python `f"{x:.Nf}"`.
    public static func fixed(_ x: Double, _ digits: Int) -> String {
        if x.isNaN { return "nan" }
        if x.isInfinite { return x < 0 ? "-inf" : "inf" }
        return String(format: "%.\(digits)f", x)
    }

    /// Python `repr(float)`. With `json` true, the non-finite spellings are the ones `json.dumps` writes.
    public static func repr(_ x: Double, json: Bool = false) -> String {
        if x.isNaN { return json ? "NaN" : "nan" }
        if x.isInfinite {
            if json { return x < 0 ? "-Infinity" : "Infinity" }
            return x < 0 ? "-inf" : "inf"
        }
        if x == 0 { return x.sign == .minus ? "-0.0" : "0.0" }
        // Swift prints the shortest digits that round-trip, as Python does. Only the
        // switch to exponent form differs: Python uses it below 1e-4 and from 1e16.
        let shortest = "\(x)"
        let mag = abs(x)
        let wantExp = mag < 1e-4 || mag >= 1e16
        let hasExp = shortest.contains("e")
        if wantExp == hasExp {
            return wantExp ? normalizeExponent(shortest) : shortest
        }
        // Rebuild from the shortest digits and the decimal exponent.
        var digits = ""
        var exp10 = 0
        var mantissa = shortest
        if let e = shortest.firstIndex(of: "e") {
            mantissa = String(shortest[..<e])
            exp10 = Int(shortest[shortest.index(after: e)...]) ?? 0
        }
        let negative = mantissa.hasPrefix("-")
        if negative { mantissa.removeFirst() }
        var pointAt = mantissa.count
        if let dot = mantissa.firstIndex(of: ".") {
            pointAt = mantissa.distance(from: mantissa.startIndex, to: dot)
            mantissa.remove(at: dot)
        }
        digits = mantissa
        var leading = 0
        while leading < digits.count - 1 && digits.hasPrefix("0") {
            digits.removeFirst()
            leading += 1
        }
        while digits.count > 1 && digits.hasSuffix("0") { digits.removeLast() }
        // Value = 0.d1d2... * 10^(pointAt - leading + exp10)
        let decExp = pointAt - leading + exp10
        var out = negative ? "-" : ""
        if wantExp {
            let e = decExp - 1
            out += String(digits.first!)
            if digits.count > 1 { out += "." + digits.dropFirst() }
            out += "e" + (e < 0 ? "-" : "+") + (abs(e) < 10 ? "0" : "") + String(abs(e))
        } else if decExp <= 0 {
            out += "0." + String(repeating: "0", count: -decExp) + digits
        } else if decExp >= digits.count {
            out += digits + String(repeating: "0", count: decExp - digits.count) + ".0"
        } else {
            let cut = digits.index(digits.startIndex, offsetBy: decExp)
            out += digits[..<cut] + "." + digits[cut...]
        }
        return out
    }

    private static func normalizeExponent(_ s: String) -> String {
        guard let e = s.firstIndex(of: "e") else { return s }
        var mantissa = String(s[..<e])
        if mantissa.hasSuffix(".0") { mantissa.removeLast(2) }
        let raw = Int(s[s.index(after: e)...]) ?? 0
        return mantissa + "e" + (raw < 0 ? "-" : "+") + (abs(raw) < 10 ? "0" : "") + String(abs(raw))
    }
}

/// Python `str` predicates on one code point.
public enum PyChar {
    /// Python `str.isprintable` for one character.
    public static func isPrintable(_ u: Unicode.Scalar) -> Bool {
        if u.value == 0x20 { return true }
        if u.value < 0x7F { return u.value > 0x20 }
        switch u.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator,
             .spaceSeparator:
            return false
        default:
            return true
        }
    }

    /// Python `str.isalpha` for one character.
    public static func isAlpha(_ u: Unicode.Scalar) -> Bool {
        if u.value < 0x80 {
            return (u.value >= 0x41 && u.value <= 0x5A) || (u.value >= 0x61 && u.value <= 0x7A)
        }
        switch u.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
            return true
        default:
            return false
        }
    }

    /// Python `str.isdecimal` for one character.
    public static func isDecimal(_ u: Unicode.Scalar) -> Bool {
        if u.value < 0x80 { return u.value >= 0x30 && u.value <= 0x39 }
        return u.properties.generalCategory == .decimalNumber
    }

    /// Python `str.isdigit` for one character.
    public static func isDigit(_ u: Unicode.Scalar) -> Bool {
        if u.value < 0x80 { return u.value >= 0x30 && u.value <= 0x39 }
        if u.properties.generalCategory == .decimalNumber { return true }
        return u.properties.numericType == .digit
    }

    /// Python `str.isnumeric` for one character.
    public static func isNumeric(_ u: Unicode.Scalar) -> Bool {
        if u.value < 0x80 { return u.value >= 0x30 && u.value <= 0x39 }
        return u.properties.numericType != nil
    }

    /// Python `str.isalnum` for one character.
    public static func isAlnum(_ u: Unicode.Scalar) -> Bool {
        isAlpha(u) || isDecimal(u) || isDigit(u) || isNumeric(u)
    }

    /// Python `str.isspace` for one character.
    public static func isSpace(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x09...0x0D, 0x1C...0x1F, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F,
             0x3000:
            return true
        default:
            return false
        }
    }
}

extension String {
    /// Python `str.isprintable`. True for the empty string.
    public var pyIsPrintable: Bool {
        for u in unicodeScalars where !PyChar.isPrintable(u) { return false }
        return true
    }

    /// Python `str.isalnum`. False for the empty string.
    public var pyIsAlnum: Bool {
        if isEmpty { return false }
        for u in unicodeScalars where !PyChar.isAlnum(u) { return false }
        return true
    }

    /// Python `str.strip()` with no argument.
    public func pyStrip() -> String {
        var view = Substring.UnicodeScalarView(unicodeScalars)
        while let f = view.first, PyChar.isSpace(f) { view.removeFirst() }
        while let l = view.last, PyChar.isSpace(l) { view.removeLast() }
        return String(view)
    }

    /// Python `str.strip(chars)`.
    public func pyStrip(_ chars: String) -> String {
        let set = Set(chars.unicodeScalars)
        var view = Substring.UnicodeScalarView(unicodeScalars)
        while let f = view.first, set.contains(f) { view.removeFirst() }
        while let l = view.last, set.contains(l) { view.removeLast() }
        return String(view)
    }

    /// Python `len(s)`: code points, not grapheme clusters.
    public var pyLen: Int { unicodeScalars.count }

    /// Python `s[:n]`, counted in code points.
    public func pyPrefix(_ n: Int) -> String {
        if n <= 0 { return "" }
        var view = String.UnicodeScalarView()
        var k = 0
        for u in unicodeScalars {
            if k >= n { break }
            view.append(u)
            k += 1
        }
        return String(view)
    }

    /// Python `s[from:to]`, counted in code points. Negative bounds are not supported.
    public func pySlice(_ from: Int, _ to: Int? = nil) -> String {
        var view = String.UnicodeScalarView()
        var k = 0
        for u in unicodeScalars {
            if let to, k >= to { break }
            if k >= from { view.append(u) }
            k += 1
        }
        return String(view)
    }
}

extension Array where Element == UInt8 {
    /// Python `bytes.strip()`: ASCII whitespace from both ends.
    public func pyStripASCII() -> [UInt8] {
        func ws(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
        var lo = 0
        var hi = count
        while lo < hi && ws(self[lo]) { lo += 1 }
        while hi > lo && ws(self[hi - 1]) { hi -= 1 }
        return Array(self[lo..<hi])
    }
}
