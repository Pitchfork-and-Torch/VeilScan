// Visible text of an iXML note. Port of `_ixml_visible` in `veilscan.hunt.audio`.
//
// The reference parses with a namespace-aware expat and no DTD. This reader accepts and
// rejects the same documents: a rejected note is reported raw, an accepted one as the
// text and tail of every element in document order.

enum AudioXML {
    /// `_ixml_visible`: (method, visible text). DOCTYPE and ENTITY blocks are not parsed.
    static func visible(_ text: String) -> (method: String, text: String) {
        let upper = Array(text.uppercased().utf8)
        if upper.find(Array("<!DOCTYPE".utf8)) >= 0 || upper.find(Array("<!ENTITY".utf8)) >= 0 {
            return ("ixml:raw", text)
        }
        var body = Array(text.utf8)
        let decl = body.find([0x3C, 0x3F])
        if decl != -1 {
            let end = body.find([0x3F, 0x3E], from: decl)
            if end != -1 { body = Array(body[(end + 2)...]) }
        }
        let start = body.find([0x3C])
        if start < 0 { return ("ixml:raw", text) }
        let doc = String(decoding: body[start...], as: UTF8.self)
        var parser = XMLTextReader(doc)
        guard let parts = parser.run() else { return ("ixml:raw", text) }
        return ("ixml:text", parts.joined(separator: "\n"))
    }
}

private struct XMLTextReader {
    private let s: [UInt32]
    private let n: Int
    private var p = 0

    private var texts: [String?] = []
    private var tails: [String?] = []
    private var pending = String.UnicodeScalarView()
    private var last = -1
    private var lastClosed = false

    private var open: [(nameStart: Int, nameEnd: Int, index: Int, declared: [String])] = []
    private var bindings: [String: [String]] = [:]

    private static let xmlNamespace = "http://www.w3.org/XML/1998/namespace"
    private static let xmlnsNamespace = "http://www.w3.org/2000/xmlns/"

    init(_ text: String) {
        s = text.unicodeScalars.map { $0.value }
        n = s.count
    }

    /// Stripped text and tail of each element in document order, or nil when the document is not well formed.
    mutating func run() -> [String]? {
        guard prolog(), content(), epilog() else { return nil }
        var parts: [String] = []
        for i in 0..<texts.count {
            if let t = texts[i] { parts.append(t) }
            if let t = tails[i] { parts.append(t) }
        }
        return parts
    }

    // MARK: Character classes

    @inline(__always)
    private static func isSpace(_ c: UInt32) -> Bool {
        c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09
    }

    @inline(__always)
    private static func isInvalid(_ c: UInt32) -> Bool {
        if c < 0x20 { return c != 0x09 && c != 0x0A && c != 0x0D }
        return c == 0xFFFE || c == 0xFFFF
    }

    @inline(__always)
    private static func inTable(_ pages: [UInt8], _ c: UInt32) -> Bool {
        let word = XMLNameTables.namingBitmap[(Int(pages[Int(c >> 8)]) << 3) + Int((c & 0xFF) >> 5)]
        return word & (1 << (c & 0x1F)) != 0
    }

    private static func isNameStart(_ c: UInt32) -> Bool {
        if c < 0x80 {
            return (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F
        }
        return c < 0x10000 && inTable(XMLNameTables.nameStartPages, c)
    }

    private static func isNameChar(_ c: UInt32) -> Bool {
        if c < 0x80 {
            return (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39)
                || c == 0x5F || c == 0x2E || c == 0x2D
        }
        return c < 0x10000 && inTable(XMLNameTables.namePages, c)
    }

    private func at(_ i: Int, _ literal: StaticString) -> Bool {
        let k = literal.utf8CodeUnitCount
        if i + k > n { return false }
        return literal.withUTF8Buffer { b in
            for j in 0..<k where s[i + j] != UInt32(b[j]) { return false }
            return true
        }
    }

    private func string(_ from: Int, _ to: Int) -> String {
        var view = String.UnicodeScalarView()
        for i in from..<to { view.append(Unicode.Scalar(s[i])!) }
        return String(view)
    }

    // MARK: Prolog and epilog

    private mutating func prolog() -> Bool {
        if at(0, "<?xml") && n > 5 && (XMLTextReader.isSpace(s[5]) || s[5] == 0x3F) {
            p = 2
            guard let body = instruction(allowDeclaration: true) else { return false }
            if !declaration(body.from, body.to) { return false }
        }
        while true {
            while p < n && XMLTextReader.isSpace(s[p]) { p += 1 }
            if p + 1 >= n || s[p] != 0x3C { return false }
            if s[p + 1] == 0x3F {
                p += 2
                if instruction(allowDeclaration: false) == nil { return false }
            } else if s[p + 1] == 0x21 {
                if !at(p, "<!--") { return false }
                p += 4
                if !comment() { return false }
            } else {
                return true
            }
        }
    }

    private mutating func epilog() -> Bool {
        while true {
            while p < n && XMLTextReader.isSpace(s[p]) { p += 1 }
            if p >= n { return true }
            if at(p, "<?") {
                p += 2
                if instruction(allowDeclaration: false) == nil { return false }
            } else if at(p, "<!--") {
                p += 4
                if !comment() { return false }
            } else {
                return false
            }
        }
    }

    /// A processing instruction. `p` sits after "<?" and ends after "?>". Returns the span after the target.
    private mutating func instruction(allowDeclaration: Bool) -> (from: Int, to: Int)? {
        let target = p
        if p >= n || !XMLTextReader.isNameStart(s[p]) { return nil }
        p += 1
        while p < n && XMLTextReader.isNameChar(s[p]) { p += 1 }
        if p >= n { return nil }
        if p - target == 3 {
            let x = s[target], m = s[target + 1], l = s[target + 2]
            if (x == 0x78 || x == 0x58) && (m == 0x6D || m == 0x4D) && (l == 0x6C || l == 0x4C) {
                if !(x == 0x78 && m == 0x6D && l == 0x6C) || !allowDeclaration { return nil }
            }
        }
        let from = p
        if XMLTextReader.isSpace(s[p]) {
            p += 1
            while p < n {
                let c = s[p]
                if XMLTextReader.isInvalid(c) { return nil }
                if c == 0x3F && p + 1 < n && s[p + 1] == 0x3E {
                    let to = p
                    p += 2
                    return (from, to)
                }
                p += 1
            }
            return nil
        }
        if s[p] == 0x3F && p + 1 < n && s[p + 1] == 0x3E {
            p += 2
            return (from, from)
        }
        return nil
    }

    /// A comment. `p` sits after "<!--" and ends after "-->".
    private mutating func comment() -> Bool {
        while p < n {
            let c = s[p]
            if XMLTextReader.isInvalid(c) { return false }
            if c == 0x2D && p + 1 < n && s[p + 1] == 0x2D {
                if p + 2 < n && s[p + 2] == 0x3E {
                    p += 3
                    return true
                }
                return false
            }
            p += 1
        }
        return false
    }

    /// The pseudo-attributes of an XML declaration: version, then optional encoding and standalone.
    private func declaration(_ from: Int, _ to: Int) -> Bool {
        var q = from

        func ascii(_ i: Int) -> Int {
            i < to && s[i] < 0x80 ? Int(s[i]) : -1
        }
        func space(_ c: Int) -> Bool {
            c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09
        }
        // 0 fails, 1 is a pair, 2 is the end of the declaration.
        func pair(_ name: inout (Int, Int), _ value: inout (Int, Int)) -> Int {
            if q == to { return 2 }
            if !space(ascii(q)) { return 0 }
            repeat { q += 1 } while space(ascii(q))
            if q == to { return 2 }
            let nameStart = q
            var nameEnd = q
            while true {
                let c = ascii(q)
                if c == -1 { return 0 }
                if c == 0x3D {
                    nameEnd = q
                    break
                }
                if space(c) {
                    nameEnd = q
                    var d: Int
                    repeat {
                        q += 1
                        d = ascii(q)
                    } while space(d)
                    if d != 0x3D { return 0 }
                    break
                }
                q += 1
            }
            if q == nameStart { return 0 }
            q += 1
            var c = ascii(q)
            while space(c) {
                q += 1
                c = ascii(q)
            }
            if c != 0x22 && c != 0x27 { return 0 }
            let quote = c
            q += 1
            let valueStart = q
            while true {
                c = ascii(q)
                if c == quote { break }
                let ok = (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || (c >= 0x30 && c <= 0x39)
                    || c == 0x2E || c == 0x2D || c == 0x5F
                if !ok { return 0 }
                q += 1
            }
            name = (nameStart, nameEnd)
            value = (valueStart, q)
            q += 1
            return 1
        }
        func matches(_ span: (Int, Int), _ literal: StaticString) -> Bool {
            span.1 - span.0 == literal.utf8CodeUnitCount && at(span.0, literal)
        }

        var name = (0, 0)
        var value = (0, 0)
        if pair(&name, &value) != 1 || !matches(name, "version") { return false }
        var state = pair(&name, &value)
        if state == 0 { return false }
        if state == 2 { return true }
        if matches(name, "encoding") {
            let c = ascii(value.0)
            if !((c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A)) { return false }
            state = pair(&name, &value)
            if state == 0 { return false }
            if state == 2 { return true }
        }
        if !matches(name, "standalone") { return false }
        if !matches(value, "yes") && !matches(value, "no") { return false }
        while space(ascii(q)) { q += 1 }
        return q == to
    }

    // MARK: Content

    private mutating func flush() {
        if pending.isEmpty { return }
        if last >= 0 {
            let text = String(pending).pyStrip()
            if !text.isEmpty {
                if lastClosed { tails[last] = text } else { texts[last] = text }
            }
        }
        pending = String.UnicodeScalarView()
    }

    private mutating func content() -> Bool {
        p += 1
        if !startTag() { return false }
        while !open.isEmpty {
            if p >= n { return false }
            let c = s[p]
            if c == 0x3C {
                if p + 1 >= n { return false }
                let d = s[p + 1]
                if d == 0x2F {
                    p += 2
                    if !endTag() { return false }
                } else if d == 0x21 {
                    if at(p, "<!--") {
                        p += 4
                        if !comment() { return false }
                    } else if at(p, "<![CDATA[") {
                        p += 9
                        if !cdata() { return false }
                    } else {
                        return false
                    }
                } else if d == 0x3F {
                    p += 2
                    if instruction(allowDeclaration: false) == nil { return false }
                } else {
                    p += 1
                    if !startTag() { return false }
                }
            } else if c == 0x26 {
                p += 1
                guard let u = reference() else { return false }
                pending.append(Unicode.Scalar(u)!)
            } else if c == 0x0D {
                pending.append("\n")
                p += (p + 1 < n && s[p + 1] == 0x0A) ? 2 : 1
            } else if c == 0x5D {
                if at(p, "]]>") { return false }
                pending.append("]")
                p += 1
            } else {
                if XMLTextReader.isInvalid(c) { return false }
                pending.append(Unicode.Scalar(c)!)
                p += 1
            }
        }
        return true
    }

    /// A CDATA section. `p` sits after "<![CDATA[" and ends after "]]>".
    private mutating func cdata() -> Bool {
        while p < n {
            let c = s[p]
            if c == 0x5D && at(p, "]]>") {
                p += 3
                return true
            }
            if c == 0x0D {
                pending.append("\n")
                p += (p + 1 < n && s[p + 1] == 0x0A) ? 2 : 1
                continue
            }
            if XMLTextReader.isInvalid(c) { return false }
            pending.append(Unicode.Scalar(c)!)
            p += 1
        }
        return false
    }

    /// A reference. `p` sits after "&" and ends after ";". Returns the character it stands for.
    private mutating func reference() -> UInt32? {
        if p >= n { return nil }
        if s[p] == 0x23 {
            p += 1
            if p >= n { return nil }
            var value: UInt32 = 0
            if s[p] == 0x78 {
                p += 1
                var digits = 0
                while p < n {
                    let c = s[p]
                    var d: UInt32
                    if c >= 0x30 && c <= 0x39 {
                        d = c - 0x30
                    } else if c >= 0x41 && c <= 0x46 {
                        d = c - 0x41 + 10
                    } else if c >= 0x61 && c <= 0x66 {
                        d = c - 0x61 + 10
                    } else {
                        break
                    }
                    if value < 0x110000 { value = (value << 4) | d }
                    digits += 1
                    p += 1
                }
                if digits == 0 { return nil }
            } else {
                var digits = 0
                while p < n, s[p] >= 0x30, s[p] <= 0x39 {
                    if value < 0x110000 { value = value * 10 + (s[p] - 0x30) }
                    digits += 1
                    p += 1
                }
                if digits == 0 { return nil }
            }
            if p >= n || s[p] != 0x3B { return nil }
            p += 1
            if value >= 0x110000 || (value >= 0xD800 && value <= 0xDFFF) { return nil }
            if value == 0xFFFE || value == 0xFFFF { return nil }
            if value < 0x20 && value != 0x09 && value != 0x0A && value != 0x0D { return nil }
            return value
        }
        let start = p
        if !XMLTextReader.isNameStart(s[p]) { return nil }
        p += 1
        while p < n && XMLTextReader.isNameChar(s[p]) { p += 1 }
        if p >= n || s[p] != 0x3B { return nil }
        let len = p - start
        p += 1
        if len == 2 && at(start, "lt") { return 0x3C }
        if len == 2 && at(start, "gt") { return 0x3E }
        if len == 3 && at(start, "amp") { return 0x26 }
        if len == 4 && at(start, "quot") { return 0x22 }
        if len == 4 && at(start, "apos") { return 0x27 }
        return nil
    }

    /// A qualified name with at most one colon. Returns the colon position, or -1.
    private mutating func qualifiedName() -> Int? {
        if p >= n || !XMLTextReader.isNameStart(s[p]) { return nil }
        p += 1
        var colon = -1
        while p < n {
            let c = s[p]
            if XMLTextReader.isNameChar(c) {
                p += 1
            } else if c == 0x3A {
                if colon >= 0 { return nil }
                colon = p
                p += 1
                if p >= n || !XMLTextReader.isNameStart(s[p]) { return nil }
                p += 1
            } else {
                break
            }
        }
        return colon
    }

    /// A start or empty-element tag. `p` sits on the first character of the name.
    private mutating func startTag() -> Bool {
        let nameStart = p
        guard let nameColon = qualifiedName() else { return false }
        let nameEnd = p
        var attributes: [(from: Int, colon: Int, to: Int, value: String)] = []
        var empty = false
        if p >= n { return false }
        var c = s[p]
        if XMLTextReader.isSpace(c) {
            while p < n && XMLTextReader.isSpace(s[p]) { p += 1 }
            if p >= n { return false }
            c = s[p]
            while c != 0x3E && c != 0x2F {
                let from = p
                guard let colon = qualifiedName() else { return false }
                let to = p
                while p < n && XMLTextReader.isSpace(s[p]) { p += 1 }
                if p >= n || s[p] != 0x3D { return false }
                p += 1
                while p < n && XMLTextReader.isSpace(s[p]) { p += 1 }
                if p >= n || (s[p] != 0x22 && s[p] != 0x27) { return false }
                let quote = s[p]
                p += 1
                var value = String.UnicodeScalarView()
                while true {
                    if p >= n { return false }
                    let v = s[p]
                    if v == quote { break }
                    if v == 0x3C || XMLTextReader.isInvalid(v) { return false }
                    if v == 0x26 {
                        p += 1
                        guard let u = reference() else { return false }
                        value.append(Unicode.Scalar(u)!)
                    } else if v == 0x0D {
                        value.append(" ")
                        p += (p + 1 < n && s[p + 1] == 0x0A) ? 2 : 1
                    } else if v == 0x0A || v == 0x09 {
                        value.append(" ")
                        p += 1
                    } else {
                        value.append(Unicode.Scalar(v)!)
                        p += 1
                    }
                }
                p += 1
                attributes.append((from, colon, to, String(value)))
                if p >= n { return false }
                c = s[p]
                if XMLTextReader.isSpace(c) {
                    while p < n && XMLTextReader.isSpace(s[p]) { p += 1 }
                    if p >= n { return false }
                    c = s[p]
                    if c != 0x3E && c != 0x2F && !XMLTextReader.isNameStart(c) { return false }
                } else if c != 0x3E && c != 0x2F {
                    return false
                }
            }
        }
        if c == 0x2F {
            p += 1
            if p >= n || s[p] != 0x3E { return false }
            empty = true
        } else if c != 0x3E {
            return false
        }
        p += 1

        guard let declared = bind(attributes) else { return false }
        if nameColon >= 0 {
            let prefix = string(nameStart, nameColon)
            if prefix != "xml" && bindings[prefix]?.last == nil { return false }
        }

        flush()
        let index = texts.count
        texts.append(nil)
        tails.append(nil)
        last = index
        lastClosed = false
        if empty {
            unbind(declared)
            lastClosed = true
        } else {
            open.append((nameStart, nameEnd, index, declared))
        }
        return true
    }

    /// Namespace declarations and attribute name checks. Returns the prefixes declared here.
    private mutating func bind(_ attributes: [(from: Int, colon: Int, to: Int, value: String)]) -> [String]? {
        if attributes.isEmpty { return [] }
        var seen = Set<String>()
        var declared: [String] = []
        var prefixed: [(prefix: String, local: String)] = []
        var failed = false
        for a in attributes {
            if !seen.insert(string(a.from, a.to)).inserted {
                failed = true
                break
            }
            if a.colon < 0 {
                if a.to - a.from == 5 && at(a.from, "xmlns") {
                    if !declare("", a.value) {
                        failed = true
                        break
                    }
                    declared.append("")
                }
                continue
            }
            let prefix = string(a.from, a.colon)
            let local = string(a.colon + 1, a.to)
            if prefix == "xmlns" {
                if !declare(local, a.value) {
                    failed = true
                    break
                }
                declared.append(local)
            } else {
                prefixed.append((prefix, local))
            }
        }
        if !failed {
            var expanded = Set<String>()
            for a in prefixed {
                let uri: String
                if a.prefix == "xml" {
                    uri = XMLTextReader.xmlNamespace
                } else if let bound = bindings[a.prefix]?.last {
                    uri = bound
                } else {
                    failed = true
                    break
                }
                if !expanded.insert(uri + "}" + a.local).inserted {
                    failed = true
                    break
                }
            }
        }
        if failed {
            unbind(declared)
            return nil
        }
        return declared
    }

    private mutating func declare(_ prefix: String, _ uri: String) -> Bool {
        if uri.isEmpty && !prefix.isEmpty { return false }
        if prefix == "xmlns" { return false }
        if uri.utf8.contains(0x7D) { return false }
        let mustBeXML = prefix == "xml"
        if mustBeXML != (uri == XMLTextReader.xmlNamespace) { return false }
        if uri == XMLTextReader.xmlnsNamespace { return false }
        bindings[prefix, default: []].append(uri)
        return true
    }

    private mutating func unbind(_ declared: [String]) {
        for prefix in declared { bindings[prefix]?.removeLast() }
    }

    /// An end tag. `p` sits after "</".
    private mutating func endTag() -> Bool {
        let start = p
        if p >= n || !XMLTextReader.isNameStart(s[p]) { return false }
        p += 1
        while p < n && (XMLTextReader.isNameChar(s[p]) || s[p] == 0x3A) { p += 1 }
        let end = p
        while p < n && XMLTextReader.isSpace(s[p]) { p += 1 }
        if p >= n || s[p] != 0x3E { return false }
        p += 1
        guard let top = open.last else { return false }
        if end - start != top.nameEnd - top.nameStart { return false }
        for i in 0..<(end - start) where s[start + i] != s[top.nameStart + i] { return false }
        open.removeLast()
        unbind(top.declared)
        flush()
        last = top.index
        lastClosed = true
        return true
    }
}

/// Name character tables of XML 1.0, indexed by code point page.
private enum XMLNameTables {
    static let namingBitmap: [UInt32] = [
        0x00000000, 0x00000000, 0x00000000, 0x00000000, 0x00000000, 0x00000000, 0x00000000, 0x00000000,
        0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF,
        0x00000000, 0x04000000, 0x87FFFFFE, 0x07FFFFFE, 0x00000000, 0x00000000, 0xFF7FFFFF, 0xFF7FFFFF,
        0xFFFFFFFF, 0x7FF3FFFF, 0xFFFFFDFE, 0x7FFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFE00F, 0xFC31FFFF,
        0x00FFFFFF, 0x00000000, 0xFFFF0000, 0xFFFFFFFF, 0xFFFFFFFF, 0xF80001FF, 0x00000003, 0x00000000,
        0x00000000, 0x00000000, 0x00000000, 0x00000000, 0xFFFFD740, 0xFFFFFFFB, 0x547F7FFF, 0x000FFFFD,
        0xFFFFDFFE, 0xFFFFFFFF, 0xDFFEFFFF, 0xFFFFFFFF, 0xFFFF0003, 0xFFFFFFFF, 0xFFFF199F, 0x033FCFFF,
        0x00000000, 0xFFFE0000, 0x027FFFFF, 0xFFFFFFFE, 0x0000007F, 0x00000000, 0xFFFF0000, 0x000707FF,
        0x00000000, 0x07FFFFFE, 0x000007FE, 0xFFFE0000, 0xFFFFFFFF, 0x7CFFFFFF, 0x002F7FFF, 0x00000060,
        0xFFFFFFE0, 0x23FFFFFF, 0xFF000000, 0x00000003, 0xFFF99FE0, 0x03C5FDFF, 0xB0000000, 0x00030003,
        0xFFF987E0, 0x036DFDFF, 0x5E000000, 0x001C0000, 0xFFFBAFE0, 0x23EDFDFF, 0x00000000, 0x00000001,
        0xFFF99FE0, 0x23CDFDFF, 0xB0000000, 0x00000003, 0xD63DC7E0, 0x03BFC718, 0x00000000, 0x00000000,
        0xFFFDDFE0, 0x03EFFDFF, 0x00000000, 0x00000003, 0xFFFDDFE0, 0x03EFFDFF, 0x40000000, 0x00000003,
        0xFFFDDFE0, 0x03FFFDFF, 0x00000000, 0x00000003, 0x00000000, 0x00000000, 0x00000000, 0x00000000,
        0xFFFFFFFE, 0x000D7FFF, 0x0000003F, 0x00000000, 0xFEF02596, 0x200D6CAE, 0x0000001F, 0x00000000,
        0x00000000, 0x00000000, 0xFFFFFEFF, 0x000003FF, 0x00000000, 0x00000000, 0x00000000, 0x00000000,
        0x00000000, 0x00000000, 0x00000000, 0x00000000, 0x00000000, 0xFFFFFFFF, 0xFFFF003F, 0x007FFFFF,
        0x0007DAED, 0x50000000, 0x82315001, 0x002C62AB, 0x40000000, 0xF580C900, 0x00000007, 0x02010800,
        0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0x0FFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0x03FFFFFF,
        0x3F3FFFFF, 0xFFFFFFFF, 0xAAFF3F3F, 0x3FFFFFFF, 0xFFFFFFFF, 0x5FDFFFFF, 0x0FCF1FDC, 0x1FDC1FFF,
        0x00000000, 0x00004C40, 0x00000000, 0x00000000, 0x00000007, 0x00000000, 0x00000000, 0x00000000,
        0x00000080, 0x000003FE, 0xFFFFFFFE, 0xFFFFFFFF, 0x001FFFFF, 0xFFFFFFFE, 0xFFFFFFFF, 0x07FFFFFF,
        0xFFFFFFE0, 0x00001FFF, 0x00000000, 0x00000000, 0x00000000, 0x00000000, 0x00000000, 0x00000000,
        0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0x0000003F, 0x00000000, 0x00000000,
        0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0x0000000F, 0x00000000, 0x00000000,
        0x00000000, 0x07FF6000, 0x87FFFFFE, 0x07FFFFFE, 0x00000000, 0x00800000, 0xFF7FFFFF, 0xFF7FFFFF,
        0x00FFFFFF, 0x00000000, 0xFFFF0000, 0xFFFFFFFF, 0xFFFFFFFF, 0xF80001FF, 0x00030003, 0x00000000,
        0xFFFFFFFF, 0xFFFFFFFF, 0x0000003F, 0x00000003, 0xFFFFD7C0, 0xFFFFFFFB, 0x547F7FFF, 0x000FFFFD,
        0xFFFFDFFE, 0xFFFFFFFF, 0xDFFEFFFF, 0xFFFFFFFF, 0xFFFF007B, 0xFFFFFFFF, 0xFFFF199F, 0x033FCFFF,
        0x00000000, 0xFFFE0000, 0x027FFFFF, 0xFFFFFFFE, 0xFFFE007F, 0xBBFFFFFB, 0xFFFF0016, 0x000707FF,
        0x00000000, 0x07FFFFFE, 0x0007FFFF, 0xFFFF03FF, 0xFFFFFFFF, 0x7CFFFFFF, 0xFFEF7FFF, 0x03FF3DFF,
        0xFFFFFFEE, 0xF3FFFFFF, 0xFF1E3FFF, 0x0000FFCF, 0xFFF99FEE, 0xD3C5FDFF, 0xB080399F, 0x0003FFCF,
        0xFFF987E4, 0xD36DFDFF, 0x5E003987, 0x001FFFC0, 0xFFFBAFEE, 0xF3EDFDFF, 0x00003BBF, 0x0000FFC1,
        0xFFF99FEE, 0xF3CDFDFF, 0xB0C0398F, 0x0000FFC3, 0xD63DC7EC, 0xC3BFC718, 0x00803DC7, 0x0000FF80,
        0xFFFDDFEE, 0xC3EFFDFF, 0x00603DDF, 0x0000FFC3, 0xFFFDDFEC, 0xC3EFFDFF, 0x40603DDF, 0x0000FFC3,
        0xFFFDDFEC, 0xC3FFFDFF, 0x00803DCF, 0x0000FFC3, 0x00000000, 0x00000000, 0x00000000, 0x00000000,
        0xFFFFFFFE, 0x07FF7FFF, 0x03FF7FFF, 0x00000000, 0xFEF02596, 0x3BFF6CAE, 0x03FF3F5F, 0x00000000,
        0x03000000, 0xC2A003FF, 0xFFFFFEFF, 0xFFFE03FF, 0xFEBF0FDF, 0x02FE3FFF, 0x00000000, 0x00000000,
        0x00000000, 0x00000000, 0x00000000, 0x00000000, 0x00000000, 0x00000000, 0x1FFF0000, 0x00000002,
        0x000000A0, 0x003EFFFE, 0xFFFFFFFE, 0xFFFFFFFF, 0x661FFFFF, 0xFFFFFFFE, 0xFFFFFFFF, 0x77FFFFFF,
    ]

    static let nameStartPages: [UInt8] = [
        0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x00, 0x00, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F,
        0x10, 0x11, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x12, 0x13,
        0x00, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x15, 0x16, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x17,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x18, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ]

    static let namePages: [UInt8] = [
        0x19, 0x03, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x00, 0x00, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25,
        0x10, 0x11, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x12, 0x13,
        0x26, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x27, 0x16, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x17,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x18, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ]
}
