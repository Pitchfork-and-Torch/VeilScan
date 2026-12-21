// PDF tokens, values, and the object scan. Port of the parser half of `veilscan.hunt.pdf`.

/// A Python exception class the reference raises while it reads a PDF.
enum PDFPyError: String, Error {
    case valueError = "ValueError"
    case indexError = "IndexError"
    case recursionError = "RecursionError"
    case overflowError = "OverflowError"
}

/// Byte classes of the reference parser and of Python `re` on `bytes`.
enum PDFChar {
    /// `_WS`: NUL, tab, LF, FF, CR, space. No vertical tab.
    @inline(__always)
    static func isWS(_ c: UInt8) -> Bool {
        c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 || c == 0x00 || c == 0x0C
    }

    /// `_DELIM`: `_WS` and `()<>[]{}/%`.
    @inline(__always)
    static func isDelim(_ c: UInt8) -> Bool {
        switch c {
        case 0x20, 0x0A, 0x0D, 0x09, 0x00, 0x0C, 0x28, 0x29, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x25:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    static func isDigit(_ c: UInt8) -> Bool {
        c >= 0x30 && c <= 0x39
    }

    /// `+-.0123456789`
    @inline(__always)
    static func startsNumber(_ c: UInt8) -> Bool {
        (c >= 0x30 && c <= 0x39) || c == 0x2B || c == 0x2D || c == 0x2E
    }

    /// `\s` of a bytes pattern, and C `isspace`: tab, LF, VT, FF, CR, space. No NUL.
    @inline(__always)
    static func isPySpace(_ c: UInt8) -> Bool {
        c == 0x20 || (c >= 0x09 && c <= 0x0D)
    }

    /// `\w` of a bytes pattern.
    @inline(__always)
    static func isWord(_ c: UInt8) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F
    }

    @inline(__always)
    static func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30...0x39: return c - 0x30
        case 0x41...0x46: return c - 0x41 + 10
        case 0x61...0x66: return c - 0x61 + 10
        default: return nil
        }
    }

    /// Python `int(bytes((a, b)), 16)` as `_parse_name` uses it: the value when it is a byte,
    /// nil where Python raises ValueError. `int` strips white space and takes a sign, so
    /// `#` can swallow a space or a plus sign next to one hex digit.
    static func nameEscape(_ a: UInt8, _ b: UInt8) -> UInt8? {
        if let hi = hexValue(a) {
            if let lo = hexValue(b) { return hi << 4 | lo }
            return isPySpace(b) ? hi : nil
        }
        guard let lo = hexValue(b) else { return nil }
        if isPySpace(a) || a == 0x2B { return lo }
        // "-0" is zero; any other negative value is not a byte.
        if a == 0x2D && lo == 0 { return 0 }
        return nil
    }
}

enum PDFNumber {
    case int(PDFInt)
    case real(Double)

    var value: PDFValue {
        switch self {
        case .int(let i): return .int(i)
        case .real(let x): return .real(x)
        }
    }
}

/// Token and value reader over one byte buffer.
struct PDFSyntax {
    let data: [UInt8]
    let n: Int

    /// CPython's default recursion limit leaves room for 1000 frames. Every value, dictionary,
    /// and array frame of the reference parser calls a helper one frame deeper, so the
    /// deepest such frame that still succeeds is 999.
    static let frameLimit = 999

    init(_ data: [UInt8]) {
        self.data = data
        self.n = data.count
    }

    /// `_skip`: white space and `%` comments.
    func skip(_ start: Int) -> Int {
        var i = start
        while i < n {
            let c = data[i]
            if PDFChar.isWS(c) {
                i += 1
                continue
            }
            if c == 0x25 {
                i += 1
                while i < n && data[i] != 10 && data[i] != 13 { i += 1 }
                continue
            }
            break
        }
        return i
    }

    /// `_boundary`
    func boundary(_ i: Int) -> Bool {
        i >= n || PDFChar.isDelim(data[i])
    }

    @inline(__always)
    func starts(_ word: StaticString, at i: Int) -> Bool {
        let count = word.utf8CodeUnitCount
        if i < 0 || i + count > n { return false }
        let p = word.utf8Start
        var k = 0
        while k < count {
            if data[i + k] != p[k] { return false }
            k += 1
        }
        return true
    }

    /// `_parse_number`: `[+-]? digits [. digits]`, as Python `int` and `float` read it.
    func parseNumber(_ start: Int) throws -> (PDFNumber, Int) {
        if start < 0 || start >= n { throw PDFPyError.indexError }
        var i = start
        if data[i] == 0x2B || data[i] == 0x2D { i += 1 }
        let body = i
        var dot = -1
        while i < n {
            let c = data[i]
            if PDFChar.isDigit(c) {
                i += 1
            } else if c == 0x2E && dot < 0 {
                dot = i
                i += 1
            } else {
                break
            }
        }
        if dot < 0 {
            guard i > body, let value = PDFInt.parse(data, start, i) else { throw PDFPyError.valueError }
            return (.int(value), i)
        }
        let digits = i - body - 1
        if digits <= 0 { throw PDFPyError.valueError }
        let negative = data[start] == 0x2D
        if digits <= 15 {
            // Both operands are exact, so one correctly rounded division gives `float(text)`.
            var mantissa = 0
            var k = body
            while k < i {
                if k != dot { mantissa = mantissa * 10 + Int(data[k] - 0x30) }
                k += 1
            }
            let value = Double(mantissa) / PDFSyntax.pow10[i - dot - 1]
            return (.real(negative ? -value : value), i)
        }
        var text = negative ? "-" : ""
        text += dot > body ? String(decoding: data[body..<dot], as: UTF8.self) : "0"
        text += "."
        text += i > dot + 1 ? String(decoding: data[(dot + 1)..<i], as: UTF8.self) : "0"
        guard let value = Double(text) else { throw PDFPyError.valueError }
        return (.real(value), i)
    }

    private static let pow10: [Double] = [
        1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    ]

    /// `_parse_name`: the bytes of the name. Its text is their Latin-1 image.
    func parseName(_ start: Int) -> ([UInt8], Int) {
        var i = start + 1
        var out: [UInt8] = []
        while i < n {
            let c = data[i]
            if PDFChar.isDelim(c) { break }
            if c == 0x23 && i + 2 < n, let value = PDFChar.nameEscape(data[i + 1], data[i + 2]) {
                out.append(value)
                i += 3
                continue
            }
            out.append(c)
            i += 1
        }
        return (out, i)
    }

    /// `_parse_lit`: a `(...)` string with escapes and balanced parentheses.
    func parseLiteral(_ start: Int) -> ([UInt8], Int) {
        var i = start + 1
        var out: [UInt8] = []
        var depth = 1
        while i < n && depth != 0 {
            let c = data[i]
            if c == 0x5C {
                if i + 1 >= n { break }
                let e = data[i + 1]
                var mapped: UInt8?
                switch e {
                case 0x6E: mapped = 10
                case 0x72: mapped = 13
                case 0x74: mapped = 9
                case 0x62: mapped = 8
                case 0x66: mapped = 12
                case 0x28, 0x29, 0x5C: mapped = e
                default: mapped = nil
                }
                if let mapped {
                    out.append(mapped)
                    i += 2
                    continue
                }
                if e == 10 || e == 13 {
                    i += 2
                    if e == 13 && i < n && data[i] == 10 { i += 1 }
                    continue
                }
                if e >= 0x30 && e <= 0x37 {
                    var octal = 0
                    var k = 0
                    i += 1
                    while k < 3 && i < n && data[i] >= 0x30 && data[i] <= 0x37 {
                        octal = (octal << 3) + Int(data[i] - 0x30)
                        i += 1
                        k += 1
                    }
                    out.append(UInt8(octal & 255))
                    continue
                }
                out.append(e)
                i += 2
                continue
            }
            if c == 0x28 {
                depth += 1
                out.append(c)
                i += 1
                continue
            }
            if c == 0x29 {
                depth -= 1
                if depth != 0 { out.append(c) }
                i += 1
                continue
            }
            out.append(c)
            i += 1
        }
        return (out, i)
    }

    /// `_parse_hex`: a `<...>` string. An odd digit count is padded with zero; a character
    /// that `bytes.fromhex` rejects empties the string.
    func parseHex(_ start: Int) -> ([UInt8], Int) {
        var i = start + 1
        var chars: [UInt8] = []
        while i < n && data[i] != 0x3E {
            if !PDFChar.isWS(data[i]) { chars.append(data[i]) }
            i += 1
        }
        if i < n && data[i] == 0x3E { i += 1 }
        if chars.count % 2 == 1 { chars.append(0x30) }
        return (PDFSyntax.fromHex(chars) ?? [], i)
    }

    /// Python `bytes.fromhex(text)`: white space may sit between byte pairs, not inside one.
    static func fromHex(_ chars: [UInt8]) -> [UInt8]? {
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        let count = chars.count
        var p = 0
        while p < count {
            if PDFChar.isPySpace(chars[p]) {
                repeat { p += 1 } while p < count && PDFChar.isPySpace(chars[p])
                if p >= count { break }
            }
            guard let top = PDFChar.hexValue(chars[p]) else { return nil }
            p += 1
            guard p < count, let bottom = PDFChar.hexValue(chars[p]) else { return nil }
            p += 1
            out.append(top << 4 | bottom)
        }
        return out
    }

    // MARK: - Values

    private struct Frame {
        var isDict: Bool
        var depth: Int
        var dict = PDFDict()
        var key: [UInt8] = []
        var array: [PDFValue] = []
    }

    private enum Entry {
        case value, dict, array
    }

    /// `_parse_value`. `depth` is the Python frame depth of that call in the reference; a
    /// nesting that would pass the recursion limit there throws `recursionError` here.
    func parseValue(_ i: Int, depth: Int) throws -> (PDFValue, Int) {
        try parse(.value, i, depth)
    }

    /// `_parse_dict`, with `i` on `<<`.
    func parseDict(_ i: Int, depth: Int) throws -> (PDFDict, Int) {
        let (value, end) = try parse(.dict, i, depth)
        return (value.dictValue ?? PDFDict(), end)
    }

    /// `_parse_array`, with `i` on `[`.
    func parseArray(_ i: Int, depth: Int) throws -> ([PDFValue], Int) {
        let (value, end) = try parse(.array, i, depth)
        return (value.arrayValue ?? [], end)
    }

    // The reference recurses through `_parse_value`, `_parse_dict`, and `_parse_array`. This
    // is the same walk with an explicit stack, so a hostile nesting cannot exhaust the
    // thread's stack. Each frame carries the depth the Python call would have.
    private func parse(_ entry: Entry, _ start: Int, _ depth: Int) throws -> (PDFValue, Int) {
        var stack: [Frame] = []
        var i = start
        var valueDepth = depth
        var wantValue = true
        if entry != .value {
            if depth > PDFSyntax.frameLimit { throw PDFPyError.recursionError }
            stack.append(Frame(isDict: entry == .dict, depth: depth))
            i += entry == .dict ? 2 : 1
            wantValue = false
        }
        while true {
            var ready: PDFValue?
            if wantValue {
                if valueDepth > PDFSyntax.frameLimit { throw PDFPyError.recursionError }
                i = skip(i)
                if i >= n { throw PDFPyError.valueError }
                let c = data[i]
                if c == 0x3C && i + 1 < n && data[i + 1] == 0x3C {
                    if valueDepth + 1 > PDFSyntax.frameLimit { throw PDFPyError.recursionError }
                    stack.append(Frame(isDict: true, depth: valueDepth + 1))
                    i += 2
                    wantValue = false
                    continue
                }
                if c == 0x5B {
                    if valueDepth + 1 > PDFSyntax.frameLimit { throw PDFPyError.recursionError }
                    stack.append(Frame(isDict: false, depth: valueDepth + 1))
                    i += 1
                    wantValue = false
                    continue
                }
                let (value, end) = try parseScalar(i, c)
                i = end
                ready = value
                wantValue = false
            } else {
                let top = stack.count - 1
                i = skip(i)
                if stack[top].isDict {
                    if i >= n {
                        ready = .dict(stack.removeLast().dict)
                    } else if data[i] == 0x3E && i + 1 < n && data[i + 1] == 0x3E {
                        i += 2
                        ready = .dict(stack.removeLast().dict)
                    } else if data[i] != 0x2F {
                        ready = .dict(stack.removeLast().dict)
                    } else {
                        let (key, end) = parseName(i)
                        i = end
                        stack[top].key = key
                        valueDepth = stack[top].depth + 1
                        wantValue = true
                        continue
                    }
                } else {
                    if i >= n {
                        ready = .array(stack.removeLast().array)
                    } else if data[i] == 0x5D {
                        i += 1
                        ready = .array(stack.removeLast().array)
                    } else {
                        valueDepth = stack[top].depth + 1
                        wantValue = true
                        continue
                    }
                }
            }
            guard let value = ready else { continue }
            if stack.isEmpty { return (value, i) }
            let top = stack.count - 1
            if stack[top].isDict {
                let key = stack[top].key
                stack[top].dict.set(key, value)
            } else {
                stack[top].array.append(value)
            }
        }
    }

    /// The part of `_parse_value` that is not a dictionary or an array. `i` is on `c`.
    private func parseScalar(_ i: Int, _ c: UInt8) throws -> (PDFValue, Int) {
        if c == 0x28 {
            let (raw, end) = parseLiteral(i)
            return (.string(raw), end)
        }
        if c == 0x3C {
            let (raw, end) = parseHex(i)
            return (.string(raw), end)
        }
        if c == 0x2F {
            let (name, end) = parseName(i)
            return (.name(name), end)
        }
        if starts("true", at: i) && boundary(i + 4) { return (.bool(true), i + 4) }
        if starts("false", at: i) && boundary(i + 5) { return (.bool(false), i + 5) }
        if starts("null", at: i) && boundary(i + 4) { return (.null, i + 4) }
        if PDFChar.startsNumber(c) {
            let (number, end) = try parseNumber(i)
            if case .int(let first) = number {
                let k = skip(end)
                if k < n && PDFChar.startsNumber(data[k]) {
                    // A second number that does not parse fails the whole value, as in Python.
                    let (number2, end2) = try parseNumber(k)
                    let k3 = skip(end2)
                    if case .int(let second) = number2, k3 < n, data[k3] == 0x52, boundary(k3 + 1) {
                        return (.ref(first, second), k3 + 1)
                    }
                }
            }
            return (number.value, end)
        }
        throw PDFPyError.valueError
    }
}

/// Sorted, merged stream spans. `contains` is `_covered` for a fixed span list.
struct PDFSpanSet {
    private var starts: [Int] = []
    private var ends: [Int] = []

    init(_ spans: [(Int, Int)]) {
        let sorted = spans.filter { $0.0 < $0.1 }.sorted { $0.0 < $1.0 }
        for (a, b) in sorted {
            if let last = ends.last, a <= last {
                if b > last { ends[ends.count - 1] = b }
            } else {
                starts.append(a)
                ends.append(b)
            }
        }
    }

    func contains(_ pos: Int) -> Bool {
        var lo = 0
        var hi = starts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= pos { lo = mid + 1 } else { hi = mid }
        }
        return lo > 0 && pos < ends[lo - 1]
    }
}

/// One PDF file: the object scan and the lookups that need the whole file.
final class PDFDocument {
    static let maxObjects = 4000
    static let maxStream = 8 * 1024 * 1024

    let data: [UInt8]
    let syntax: PDFSyntax
    /// Python frame depth of `pdf_pass` in the reference run being matched.
    let passDepth: Int

    private var bareStreams: [Int]?
    private var endStreams: [Int] = []
    private var objKeywords: [Int]?
    private var lengthCache: [LengthKey: PDFInt?] = [:]

    private struct LengthKey: Hashable {
        let num: PDFInt
        let gen: PDFInt
    }

    init(_ data: [UInt8], passDepth: Int) {
        self.data = data
        self.syntax = PDFSyntax(data)
        self.passDepth = passDepth
    }

    // MARK: - Object scan

    /// `_parse_objects`: objects, stream spans, notes. Throws where the reference lets an
    /// exception leave the scan: an object or generation number past Python's digit limit.
    func parseObjects() throws -> (objects: [PDFObject], spans: [(Int, Int)], notes: [String]) {
        var notes: [String] = []
        var spans: [(Int, Int)] = []
        var spanEnd = 0
        var found: [PDFObject] = []
        let n = data.count
        var p = 0
        // Hand-rolled `(?<![0-9])(\d+)\s+(\d+)\s+obj\b` with `finditer` order: a match resumes
        // the scan at its end, a miss retries at the next run of digits.
        scan: while p < n {
            if !PDFChar.isDigit(data[p]) {
                p += 1
                continue
            }
            if p > 0 && PDFChar.isDigit(data[p - 1]) {
                p += 1
                continue
            }
            var q = p
            while q < n && PDFChar.isDigit(data[q]) { q += 1 }
            let firstEnd = q
            while q < n && PDFChar.isPySpace(data[q]) { q += 1 }
            if q == firstEnd || q >= n || !PDFChar.isDigit(data[q]) {
                p = q
                continue
            }
            let secondStart = q
            while q < n && PDFChar.isDigit(data[q]) { q += 1 }
            let secondEnd = q
            while q < n && PDFChar.isPySpace(data[q]) { q += 1 }
            if q == secondEnd || !syntax.starts("obj", at: q) || (q + 3 < n && PDFChar.isWord(data[q + 3])) {
                // The second run of digits can still open a match of its own.
                p = secondStart
                continue
            }
            let start = p
            let end = q + 3
            p = end

            var covered = false
            if start < spanEnd {
                for (a, b) in spans where a <= start && start < b {
                    covered = true
                    break
                }
            }
            if covered || insideStream(start) { continue }
            guard let num = PDFInt.parse(data, start, firstEnd), let gen = PDFInt.parse(data, secondStart, secondEnd)
            else { throw PDFPyError.valueError }
            let object: PDFObject?
            let span: (Int, Int)?
            do {
                (object, span) = try readObject(end, num, gen, start)
            } catch {
                notes.append("skip object \(num) \(gen) at \(start)")
                continue
            }
            guard let object else { continue }
            found.append(object)
            if let span {
                spans.append(span)
                if span.1 > spanEnd { spanEnd = span.1 }
            }
            if found.count >= PDFDocument.maxObjects {
                notes.append("pdf object cap \(PDFDocument.maxObjects)")
                break scan
            }
        }
        return (found, spans, notes)
    }

    /// `_read_object`
    private func readObject(_ at: Int, _ num: PDFInt, _ gen: PDFInt, _ offset: Int) throws -> (PDFObject?, (Int, Int)?) {
        let i = syntax.skip(at)
        if i >= data.count { return (nil, nil) }
        // pdf_pass -> _parse_objects -> _read_object -> _parse_dict or _parse_value
        let depth = passDepth + 3
        if syntax.starts("<<", at: i) {
            let (dict, end) = try syntax.parseDict(i, depth: depth)
            let j = syntax.skip(end)
            var stream: Range<Int>?
            var span: (Int, Int)?
            if syntax.starts("stream", at: j) {
                (stream, span) = readStream(j, dict)
            }
            return (PDFObject(num: num, gen: gen, offset: offset, value: .dict(dict), stream: stream), span)
        }
        let (value, _) = try syntax.parseValue(i, depth: depth)
        return (PDFObject(num: num, gen: gen, offset: offset, value: value, stream: nil), nil)
    }

    /// `_read_stream`: the payload range. A missing or wrong /Length falls back to the next
    /// `endstream` within the stream cap.
    private func readStream(_ at: Int, _ dict: PDFDict) -> (Range<Int>?, (Int, Int)?) {
        let n = data.count
        var i = at + 6
        if syntax.starts("\r\n", at: i) {
            i += 2
        } else if i < n && (data[i] == 10 || data[i] == 13) {
            i += 1
        }
        if let length = lengthOf(dict)?.intValue, length >= 0, length <= PDFDocument.maxStream, i + length <= n {
            return (i..<(i + length), (i, i + length))
        }
        let end = data.find(PDFDocument.endstream, from: i, to: i + PDFDocument.maxStream)
        if end < 0 { return (nil, nil) }
        return (i..<end, (i, end))
    }

    private static let endstream = Array("endstream".utf8)
    private static let endobj = Array("endobj".utf8)

    /// `_length_of`
    private func lengthOf(_ dict: PDFDict) -> PDFInt? {
        switch dict[PDFKey.length] {
        case .int(let value)?: return value
        case .ref(let num, let gen)?: return resolveInt(num, gen)
        default: return nil
        }
    }

    /// `_resolve_int`: the integer body of the first `num gen obj ... endobj` outside a stream.
    ///
    /// The reference scans the file with `(?<![0-9])NUM\s+GEN\s+obj\b` for each lookup. Every
    /// match ends at an `obj` keyword, so the same matches come from walking the keyword list
    /// and reading backwards from each one.
    private func resolveInt(_ num: PDFInt, _ gen: PDFInt) -> PDFInt? {
        let key = LengthKey(num: num, gen: gen)
        if let cached = lengthCache[key] { return cached }
        let numText = Array(num.description.utf8)
        let genText = Array(gen.description.utf8)
        let n = data.count
        var result: PDFInt?
        for keyword in objKeywordPositions() {
            var q = keyword - 1
            while q >= 0 && PDFChar.isPySpace(data[q]) { q -= 1 }
            let genStart = q + 1 - genText.count
            if genStart < 1 || !PDFChar.isPySpace(data[genStart - 1]) || !data.hasBytes(genText, at: genStart) {
                continue
            }
            q = genStart - 1
            while q >= 0 && PDFChar.isPySpace(data[q]) { q -= 1 }
            let numStart = q + 1 - numText.count
            if numStart < 0 || !data.hasBytes(numText, at: numStart) { continue }
            if numStart > 0 && PDFChar.isDigit(data[numStart - 1]) { continue }
            if insideStream(numStart) { continue }
            let i = syntax.skip(keyword + 3)
            if i >= n || syntax.starts("<<", at: i) { continue }
            guard let (number, end) = try? syntax.parseNumber(i) else { continue }
            let j = syntax.skip(end)
            if case .int(let value) = number, data.hasBytes(PDFDocument.endobj, at: j) {
                result = value
                break
            }
        }
        lengthCache[key] = result
        return result
    }

    /// Offsets of `obj` that follow white space and end at a word boundary.
    private func objKeywordPositions() -> [Int] {
        if let known = objKeywords { return known }
        var out: [Int] = []
        let n = data.count
        var i = 1
        while i + 2 < n {
            if data[i] == 0x6F && data[i + 1] == 0x62 && data[i + 2] == 0x6A && PDFChar.isPySpace(data[i - 1])
                && (i + 3 >= n || !PDFChar.isWord(data[i + 3]))
            {
                out.append(i)
                i += 3
            } else {
                i += 1
            }
        }
        objKeywords = out
        return out
    }

    // MARK: - Stream keywords

    /// `_inside_stream`: a bare `stream` keyword is the last stream keyword that ends at or
    /// before `pos`. The keyword lists are built once; the reference searches backwards from
    /// `pos` on every call.
    func insideStream(_ pos: Int) -> Bool {
        if bareStreams == nil { indexStreamKeywords() }
        let bare = PDFDocument.lastAtMost(bareStreams ?? [], pos - 6)
        let end = PDFDocument.lastAtMost(endStreams, pos - 9)
        return bare > end
    }

    private func indexStreamKeywords() {
        var bare: [Int] = []
        var ends: [Int] = []
        let n = data.count
        let word = Array("stream".utf8)
        var i = data.find(word, from: 0)
        while i >= 0 {
            if i >= 3 && data[i - 3] == 0x65 && data[i - 2] == 0x6E && data[i - 1] == 0x64 {
                ends.append(i - 3)
            } else {
                bare.append(i)
            }
            if i + 6 >= n { break }
            i = data.find(word, from: i + 6)
        }
        bareStreams = bare
        endStreams = ends
    }

    /// Largest element that is at most `limit`, or -1. `sorted` is ascending.
    private static func lastAtMost(_ sorted: [Int], _ limit: Int) -> Int {
        var lo = 0
        var hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid] <= limit { lo = mid + 1 } else { hi = mid }
        }
        return lo > 0 ? sorted[lo - 1] : -1
    }

    // MARK: - Streams

    func rawStream(_ object: PDFObject) -> [UInt8]? {
        guard let range = object.stream else { return nil }
        return Array(data[range])
    }

    /// `_decoded`
    func decoded(_ object: PDFObject) -> [UInt8]? {
        guard let raw = rawStream(object), case .dict(let dict) = object.value else { return nil }
        return PDFFilters.decode(dict, raw)
    }
}
