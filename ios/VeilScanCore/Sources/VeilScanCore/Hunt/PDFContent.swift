// Text walks: metadata strings, invisible and white text, comments, trailing bytes.
// Port of the text half of `veilscan.hunt.pdf`.

enum PDFContent {
    /// `_dict_strings`: stripped strings of a value, depth first, at most `limit` of them.
    static func dictStrings(_ value: PDFValue, limit: Int = 24) -> [String] {
        var out: [String] = []
        func visit(_ v: PDFValue, _ depth: Int) {
            if out.count >= limit || depth > 5 { return }
            switch v {
            case .string(let raw):
                let text = PDFText.decode(raw).pyStrip()
                if !text.isEmpty { out.append(text.pyPrefix(800)) }
            case .dict(let dict):
                for item in dict.values { visit(item, depth + 1) }
            case .array(let items):
                for item in items { visit(item, depth + 1) }
            default:
                break
            }
        }
        visit(value, 0)
        return out
    }

    /// `_walk`: every dictionary of a value, parents first. An explicit stack keeps a deep
    /// nesting off the thread's stack.
    static func walk(_ value: PDFValue, _ onDict: (PDFDict) -> Void) {
        var stack: [PDFValue] = [value]
        while let top = stack.popLast() {
            switch top {
            case .dict(let dict):
                onDict(dict)
                for item in dict.values.reversed() { stack.append(item) }
            case .array(let items):
                for item in items.reversed() { stack.append(item) }
            default:
                break
            }
        }
    }

    /// `_collect_contents`: object numbers that a /Contents entry points at.
    static func collectContents(_ value: PDFValue, into ids: inout Set<PDFInt>) {
        walk(value) { dict in
            if let contents = dict[PDFKey.contents] { addRefs(contents, &ids) }
        }
    }

    /// `_add_refs`
    private static func addRefs(_ value: PDFValue, _ ids: inout Set<PDFInt>) {
        var stack: [PDFValue] = [value]
        while let top = stack.popLast() {
            switch top {
            case .ref(let num, _):
                ids.insert(num)
            case .array(let items):
                stack.append(contentsOf: items)
            default:
                break
            }
        }
    }

    // MARK: - Invisible text

    /// `_tok_edge`: the token at `i` has a delimiter or the buffer edge on both sides.
    private static func tokenEdge(_ data: [UInt8], _ i: Int, _ length: Int) -> Bool {
        let before = i == 0 || PDFChar.isDelim(data[i - 1])
        let after = i + length >= data.count || PDFChar.isDelim(data[i + length])
        return before && after
    }

    private static let bt = Array("BT".utf8)
    private static let et = Array("ET".utf8)

    /// `_invisible_strings`: text shown in rendering mode 3 inside each BT ... ET block.
    /// `passDepth` is the Python frame depth of `pdf_pass`.
    static func invisibleStrings(_ data: [UInt8], passDepth: Int) -> [String] {
        var out: [String] = []
        var i = 0
        let n = data.count
        while i < n {
            let b = data.find(bt, from: i)
            if b < 0 { break }
            if !tokenEdge(data, b, 2) {
                i = b + 2
                continue
            }
            let e = data.find(et, from: b + 2)
            if e < 0 || !tokenEdge(data, e, 2) { break }
            // pdf_pass -> _invisible_strings -> _tr3_text
            out.append(contentsOf: mode3Text(Array(data[(b + 2)..<e]), depth: passDepth + 2))
            i = e + 2
        }
        return out
    }

    /// `_tr3_text`: strings that a Tj or TJ shows while the text rendering mode is 3.
    /// `depth` is the Python frame depth of this call.
    static func mode3Text(_ chunk: [UInt8], depth: Int) -> [String] {
        let syntax = PDFSyntax(chunk)
        let n = chunk.count
        var mode = PDFInt(0)
        var found: [String] = []
        var i = 0
        while i < n {
            let c = chunk[i]
            if PDFChar.isWS(c) {
                i += 1
                continue
            }
            if c == 0x28 || (c == 0x3C && !syntax.starts("<<", at: i)) {
                let (raw, end) = c == 0x28 ? syntax.parseLiteral(i) : syntax.parseHex(i)
                let k = syntax.skip(end)
                if mode.intValue == 3 && syntax.starts("Tj", at: k) {
                    let text = PDFText.decode(raw)
                    if !text.isEmpty { found.append(text) }
                }
                i = end
                continue
            }
            if c == 0x5B {
                guard let (items, end) = try? syntax.parseArray(i, depth: depth + 1) else {
                    i += 1
                    continue
                }
                let k = syntax.skip(end)
                if mode.intValue == 3 && syntax.starts("TJ", at: k) {
                    let parts = dictStrings(.array(items))
                    if !parts.isEmpty { found.append(parts.joined()) }
                }
                i = end
                continue
            }
            if PDFChar.startsNumber(c) {
                guard let (number, end) = try? syntax.parseNumber(i) else {
                    i += 1
                    continue
                }
                let k = syntax.skip(end)
                if case .int(let value) = number, syntax.starts("Tr", at: k) {
                    mode = value
                    i = k + 2
                    continue
                }
                i = end
                continue
            }
            i += 1
        }
        return found
    }

    // MARK: - White text

    static let maxWhiteChars = 4000
    static let maxWhiteRead = 4 * 1024 * 1024

    /// `_white_text`: text a content stream shows while the fill color is white, in drawing
    /// order. Reads `g`, `rg`, `k`, `sc`, `scn` and the `q`/`Q` stack. Throws where the
    /// reference raises: an integer operand too large for a float.
    /// `depth` is the Python frame depth of this call.
    static func whiteText(_ data: [UInt8], depth: Int) throws -> String {
        let syntax = PDFSyntax(data)
        let n = data.count
        var white = false
        var stack: [Bool] = []
        var nums: [Double] = []
        var last: String?
        var parts = String.UnicodeScalarView()
        var size = 0
        var i = 0
        while i < n && size < maxWhiteChars {
            let c = data[i]
            if PDFChar.isWS(c) {
                i += 1
            } else if c == 0x28 {
                let (raw, end) = syntax.parseLiteral(i)
                i = end
                last = PDFText.decode(raw)
            } else if c == 0x3C && !syntax.starts("<<", at: i) {
                let (raw, end) = syntax.parseHex(i)
                i = end
                last = PDFText.decode(raw)
            } else if c == 0x5B {
                guard let (items, end) = try? syntax.parseArray(i, depth: depth + 1) else {
                    i += 1
                    continue
                }
                i = end
                var joined = ""
                for item in items {
                    if case .string(let raw) = item { joined += PDFText.decode(raw) }
                }
                last = joined
            } else if PDFChar.startsNumber(c) {
                guard let (number, end) = try? syntax.parseNumber(i) else {
                    i += 1
                    continue
                }
                i = end
                switch number {
                case .real(let x):
                    nums.append(x)
                case .int(let value):
                    if let small = value.intValue {
                        nums.append(Double(small))
                    } else {
                        // Python raises OverflowError from float() at 2^1024 and above.
                        guard let x = Double(value.description), x.isFinite else { throw PDFPyError.overflowError }
                        nums.append(x)
                    }
                }
            } else if c == 0x25 {
                let end = data.find([0x0A], from: i)
                i = end < 0 ? n : end
            } else if PDFChar.isDelim(c) {
                i += 1
            } else {
                var j = i
                while j < n && !PDFChar.isDelim(data[j]) { j += 1 }
                let length = j - i
                let first = data[i]
                let second: UInt8 = length > 1 ? data[i + 1] : 0
                let third: UInt8 = length > 2 ? data[i + 2] : 0
                i = j
                if length == 1 && first == 0x67 {
                    white = tail(nums, 1) { $0 == 1.0 }
                } else if length == 2 && first == 0x72 && second == 0x67 {
                    white = tail(nums, 3) { $0 == 1.0 }
                } else if length == 1 && first == 0x6B {
                    white = tail(nums, 4) { $0 == 0.0 }
                } else if (length == 2 || (length == 3 && third == 0x6E)) && first == 0x73 && second == 0x63 {
                    white = (nums.count == 1 || nums.count == 3) && nums.allSatisfy { $0 == 1.0 }
                } else if length == 1 && first == 0x71 {
                    stack.append(white)
                } else if length == 1 && first == 0x51 {
                    white = stack.popLast() ?? false
                } else if (length == 2 && first == 0x54 && (second == 0x6A || second == 0x4A))
                    || (length == 1 && (first == 0x27 || first == 0x22))
                {
                    if white, let shown = last, !shown.isEmpty {
                        parts.append(contentsOf: shown.unicodeScalars)
                        size += shown.unicodeScalars.count
                    }
                }
                nums.removeAll(keepingCapacity: true)
                last = nil
            }
        }
        return String(parts).pyPrefix(maxWhiteChars)
    }

    /// `tuple(nums[-count:]) == want`, where every element of `want` passes `isWanted`.
    private static func tail(_ nums: [Double], _ count: Int, _ isWanted: (Double) -> Bool) -> Bool {
        if nums.count < count { return false }
        for k in (nums.count - count)..<nums.count where !isWanted(nums[k]) { return false }
        return true
    }

    // MARK: - Comments and trailing bytes

    /// `_comments`: `%` lines outside stream spans that are printable and at least eight
    /// characters once stripped. The header line and `%%` lines are skipped.
    static func comments(_ data: [UInt8], _ spans: PDFSpanSet) -> [(Int, String)] {
        var out: [(Int, String)] = []
        let n = data.count
        var i = 0
        while i < n {
            if data[i] != 0x25 || spans.contains(i) {
                i += 1
                continue
            }
            var j = i + 1
            while j < n && data[j] != 10 && data[j] != 13 { j += 1 }
            let start = i
            let from = i + 1
            i = j + 1
            if data.hasBytes(pdfDash, at: from) && from + 4 <= j { continue }
            if from < j && data[from] == 0x25 { continue }
            var printable = true
            var k = from
            while k < j {
                let b = data[k]
                if b != 9 && (b > 126 || b < 32) {
                    printable = false
                    break
                }
                k += 1
            }
            if !printable { continue }
            let text = Array(data[from..<j]).latin1String().pyStrip()
            if text.unicodeScalars.count >= 8 { out.append((start, text)) }
        }
        return out
    }

    private static let pdfDash = Array("PDF-".utf8)
    private static let eof = Array("%%EOF".utf8)

    /// `_trailing`: bytes after the last `%%EOF` and one line end, unless they are blank.
    static func trailing(_ data: [UInt8]) -> [UInt8] {
        let i = data.rfind(eof)
        if i < 0 { return [] }
        var from = i + 5
        let n = data.count
        if from + 1 < n && data[from] == 13 && data[from + 1] == 10 {
            from += 2
        } else if from < n && (data[from] == 10 || data[from] == 13) {
            from += 1
        }
        var blank = true
        var k = from
        while k < n {
            let b = data[k]
            if !(b == 0 || b == 9 || b == 13 || b == 10 || b == 32) {
                blank = false
                break
            }
            k += 1
        }
        if blank { return [] }
        return Array(data[from..<n])
    }

    /// `data.count(b"%%EOF")`
    static func eofCount(_ data: [UInt8]) -> Int {
        var count = 0
        var i = data.find(eof, from: 0)
        while i >= 0 {
            count += 1
            i = data.find(eof, from: i + 5)
        }
        return count
    }

    /// `data.rfind(b"%%EOF")`
    static func lastEOF(_ data: [UInt8]) -> Int {
        data.rfind(eof)
    }

    /// `_version`: `%PDF-(\d+\.\d+)` within the first 16 bytes, else `?`.
    static func version(_ data: [UInt8]) -> String {
        let n = min(data.count, 16)
        var i = 5
        let major = i
        while i < n && PDFChar.isDigit(data[i]) { i += 1 }
        if i == major || i >= n || data[i] != 0x2E { return "?" }
        i += 1
        let minor = i
        while i < n && PDFChar.isDigit(data[i]) { i += 1 }
        if i == minor { return "?" }
        return String(decoding: data[major..<i], as: UTF8.self)
    }
}
