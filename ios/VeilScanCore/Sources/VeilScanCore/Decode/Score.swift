// Port of `veilscan.decode.score`: UTF-8 and printable gates so photo LSB noise does not invent sentences.

/// Text plausibility scoring and the candidate splitter for packed LSB bytes.
public enum Score {
    /// Source of the anchored token pattern in the reference. The matchers below implement it by hand.
    public static let tokenPattern =
        "^[A-Z]{3,}[A-Z0-9_]*:(?:[A-Z0-9_./=+\\-]{6,64}(?::[A-Z0-9_./=+\\-]{2,64})*"
        + "|[A-Z0-9_]+(?::[A-Z0-9_./=+\\-]{2,64})+)$"
    /// The same pattern without anchors, used to find tokens inside packed bytes.
    public static let tokenFindPattern =
        "[A-Z]{3,}[A-Z0-9_]*:(?:[A-Z0-9_./=+\\-]{6,64}(?::[A-Z0-9_./=+\\-]{2,64})*"
        + "|[A-Z0-9_]+(?::[A-Z0-9_./=+\\-]{2,64})+)"

    // MARK: - Byte classes of the token pattern

    /// `[A-Z]`
    @inline(__always) static func isUpper(_ b: UInt8) -> Bool { b >= 0x41 && b <= 0x5A }
    /// `[A-Z0-9_]`
    @inline(__always) static func isWord(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39) || b == 0x5F
    }
    /// `[A-Z0-9_./=+\-]`
    @inline(__always) static func isBody(_ b: UInt8) -> Bool {
        isWord(b) || b == 0x2E || b == 0x2F || b == 0x3D || b == 0x2B || b == 0x2D
    }
    /// `[\x20-\x7e]`
    @inline(__always) static func isPrintableByte(_ b: UInt8) -> Bool { b >= 0x20 && b <= 0x7E }
    /// `[\x20-\x7e\t\n\r]`
    @inline(__always) static func isTextByte(_ b: UInt8) -> Bool {
        (b >= 0x20 && b <= 0x7E) || b == 0x09 || b == 0x0A || b == 0x0D
    }

    private static let weird: Set<Unicode.Scalar> = Set(",'\"%+#$&*;<>[]{}\\|`~".unicodeScalars)

    // MARK: - Text gates

    static func isTextChar(_ u: Unicode.Scalar) -> Bool {
        if u.value == 0x09 || u.value == 0x0A || u.value == 0x0D { return true }
        return PyChar.isPrintable(u)
    }

    /// Strict UTF-8 text of a short payload with byte-order marks removed. Nil when the bytes
    /// are empty, longer than the message limit, hold a NUL, or are not valid UTF-8.
    public static func utf8Text(_ data: [UInt8]) -> String? {
        data.withUnsafeBufferPointer { utf8Text($0) }
    }

    static func utf8Text(_ data: UnsafeBufferPointer<UInt8>) -> String? {
        let n = data.count
        if n == 0 || n > Layouts.maxMessageBytes { return nil }
        var ascii = true
        for b in data {
            if b == 0 { return nil }
            if b >= 0x80 { ascii = false }
        }
        if ascii { return String(decoding: data, as: UTF8.self) }
        guard isValidUTF8(data) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard text.unicodeScalars.contains("\u{FEFF}") else { return text }
        var view = String.UnicodeScalarView()
        for u in text.unicodeScalars where u != "\u{FEFF}" { view.append(u) }
        return view.isEmpty ? nil : String(view)
    }

    /// Well-formed UTF-8 as Python's strict codec defines it: no overlong forms, no
    /// surrogates, nothing above U+10FFFF.
    static func isValidUTF8(_ p: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = p.count
        var i = 0
        while i < n {
            let b = p[i]
            if b < 0x80 {
                i += 1
            } else if b >= 0xC2 && b <= 0xDF {
                guard i + 1 < n, p[i + 1] & 0xC0 == 0x80 else { return false }
                i += 2
            } else if b >= 0xE0 && b <= 0xEF {
                guard i + 2 < n, p[i + 2] & 0xC0 == 0x80 else { return false }
                let c = p[i + 1]
                let lo: UInt8 = b == 0xE0 ? 0xA0 : 0x80
                let hi: UInt8 = b == 0xED ? 0x9F : 0xBF
                guard c >= lo && c <= hi else { return false }
                i += 3
            } else if b >= 0xF0 && b <= 0xF4 {
                guard i + 3 < n, p[i + 2] & 0xC0 == 0x80, p[i + 3] & 0xC0 == 0x80 else { return false }
                let c = p[i + 1]
                let lo: UInt8 = b == 0xF0 ? 0x90 : 0x80
                let hi: UInt8 = b == 0xF4 ? 0x8F : 0xBF
                guard c >= lo && c <= hi else { return false }
                i += 4
            } else {
                return false
            }
        }
        return true
    }

    /// Share of characters that are printable or tab, LF, CR.
    public static func printableRatio(_ text: String) -> Double {
        var total = 0
        var ok = 0
        for u in text.unicodeScalars {
            total += 1
            if isTextChar(u) { ok += 1 }
        }
        return total == 0 ? 0.0 : Double(ok) / Double(total)
    }

    private typealias Scalars = Substring.UnicodeScalarView

    private static func stripped(_ text: String) -> Scalars {
        var view = Scalars(text.unicodeScalars)
        while let f = view.first, PyChar.isSpace(f) { view.removeFirst() }
        while let l = view.last, PyChar.isSpace(l) { view.removeLast() }
        return view
    }

    /// TAG:VALUE with a long body or a second segment. Short TAG:VAL minted by noise does not pass.
    public static func looksLikeToken(_ text: String) -> Bool {
        looksLikeToken(stripped(text))
    }

    private static func looksLikeToken(_ t: Scalars) -> Bool {
        // The pattern is ASCII only and ':' is in none of its classes, so the colons fix the segments.
        var segments: [(count: Int, word: Bool, upper3: Bool)] = []
        var count = 0
        var word = true
        var upper3 = true
        var total = 0
        for u in t {
            total += 1
            if u.value == 0x3A {
                segments.append((count, word, upper3 && count >= 3))
                count = 0
                word = true
                upper3 = true
                continue
            }
            guard u.value < 0x80 else { return false }
            let b = UInt8(u.value)
            if !isBody(b) { return false }
            if !isWord(b) { word = false }
            if count < 3 && !isUpper(b) { upper3 = false }
            count += 1
        }
        segments.append((count, word, upper3 && count >= 3))
        let k = segments.count - 1
        guard k >= 1 else { return false }
        let head = segments[0]
        guard head.upper3 && head.word else { return false }
        for s in segments[2...] where s.count < 2 || s.count > 64 { return false }
        let first = segments[1]
        let longBody = first.count >= 6 && first.count <= 64
        let chained = first.word && first.count >= 1 && k >= 2
        guard longBody || chained else { return false }
        if total < 12 && k == 1 { return false }
        return true
    }

    /// Mostly letters, enough vowels, at least one space, and little punctuation noise.
    public static func looksLikeEnglish(_ text: String) -> Bool {
        looksLikeEnglish(stripped(text))
    }

    private static func looksLikeEnglish(_ t: Scalars) -> Bool {
        var total = 0
        var odd = 0
        var letters = 0
        var vowels = 0
        var hasSpace = false
        for u in t {
            total += 1
            if weird.contains(u) { odd += 1 }
            if PyChar.isAlpha(u) { letters += 1 }
            switch u.value {
            case 0x61, 0x65, 0x69, 0x6F, 0x75, 0x41, 0x45, 0x49, 0x4F, 0x55: vowels += 1
            case 0x20: hasSpace = true
            default: break
            }
        }
        if total == 0 { return false }
        if odd >= 2 { return false }
        if Double(letters) / Double(total) < 0.70 { return false }
        if letters == 0 || Double(vowels) / Double(letters) < 0.22 { return false }
        if vowels < 2 { return false }
        return hasSpace
    }

    /// A URL, a token, or English-looking text.
    public static func looksLikeMessage(_ text: String) -> Bool {
        let t = stripped(text)
        if t.isEmpty { return false }
        for prefix in ["http://", "https://", "ftp://", "www."] where hasPrefixIgnoringASCIICase(t, prefix) {
            return true
        }
        if looksLikeToken(t) { return true }
        return looksLikeEnglish(t)
    }

    private static func hasPrefixIgnoringASCIICase(_ t: Scalars, _ prefix: String) -> Bool {
        var it = t.makeIterator()
        for p in prefix.unicodeScalars {
            guard let u = it.next() else { return false }
            var v = u.value
            if v >= 0x41 && v <= 0x5A { v += 32 }
            if v != p.value { return false }
        }
        return true
    }

    /// 0 for text that is too short, not message-like, or not printable enough; otherwise a
    /// score in (0, 1] that grows with length and with framing.
    public static func scoreText(_ text: String, framed: Bool) -> Double {
        let n = text.unicodeScalars.count
        let minN = framed ? Layouts.minFramedChars : Layouts.minUnframedChars
        if n < minN { return 0.0 }
        if !looksLikeMessage(text) { return 0.0 }
        let pr = printableRatio(text)
        let need = framed ? 0.92 : 0.99
        if pr < need { return 0.0 }
        if !framed && pr < 1.0 { return 0.0 }
        let lengthTerm = min(Double(n) / 32.0, 1.0)
        var s = 0.50 * pr + 0.30 * lengthTerm + 0.20
        if framed { s = min(1.0, s + 0.15) }
        if looksLikeToken(text) { s = min(1.0, s + 0.05) }
        return s
    }

    // MARK: - Candidates in packed bytes

    /// A slice of packed bytes that may hold a message. `framed` marks a NUL-terminated
    /// segment, a length-prefixed frame, or a token.
    struct RunCandidate {
        var range: Range<Int>
        var framed: Bool
    }

    /// Unanchored token matches, leftmost first and not overlapping, as `re.findall` returns them.
    public static func findTokens(_ raw: [UInt8]) -> [Range<Int>] {
        raw.withUnsafeBufferPointer { tokenRanges($0) }
    }

    static func tokenRanges(_ p: UnsafeBufferPointer<UInt8>) -> [Range<Int>] {
        var out: [Range<Int>] = []
        let n = p.count
        // `floor` is the end of the previous match: nothing before it can be reused.
        var floor = 0
        var i = 0
        while i < n {
            guard p[i] == 0x3A else {
                i += 1
                continue
            }
            let colon = i
            // The head is the word run that ends at the colon; the leftmost start inside it
            // with three capitals wins, as the regex tries start positions left to right.
            var runStart = colon
            while runStart > floor && isWord(p[runStart - 1]) { runStart -= 1 }
            var start = -1
            var q = runStart
            while q + 3 <= colon {
                if isUpper(p[q]) && isUpper(p[q + 1]) && isUpper(p[q + 2]) {
                    start = q
                    break
                }
                q += 1
            }
            if start >= 0, let end = tokenBodyEnd(p, colon + 1) {
                out.append(start..<end)
                floor = end
                i = end
            } else {
                i = colon + 1
            }
        }
        return out
    }

    /// End of the greedy `(?::[body]{2,64})*` tail that starts at `from`.
    private static func tokenTailEnd(_ p: UnsafeBufferPointer<UInt8>, _ from: Int) -> Int {
        let n = p.count
        var e = from
        while e < n && p[e] == 0x3A {
            var j = e + 1
            while j < n && j - (e + 1) < 64 && isBody(p[j]) { j += 1 }
            if j - (e + 1) < 2 { break }
            e = j
        }
        return e
    }

    /// End of the token body that starts right after the first colon, or nil when neither alternative matches.
    private static func tokenBodyEnd(_ p: UnsafeBufferPointer<UInt8>, _ from: Int) -> Int? {
        let n = p.count
        // First alternative: a body of 6 to 64, then any number of ":segment".
        var e = from
        while e < n && e - from < 64 && isBody(p[e]) { e += 1 }
        if e - from >= 6 { return tokenTailEnd(p, e) }
        // Second alternative: a word run of any length, then at least one ":segment".
        var w = from
        while w < n && isWord(p[w]) { w += 1 }
        if w == from { return nil }
        let end = tokenTailEnd(p, w)
        return end > w ? end : nil
    }

    /// Printable runs of at least `minUnframedChars` bytes. A run starts on a printable byte
    /// and continues through printable bytes, tab, LF, and CR.
    static func runRanges(_ p: UnsafeBufferPointer<UInt8>) -> [Range<Int>] {
        var out: [Range<Int>] = []
        let n = p.count
        let need = Layouts.minUnframedChars - 1
        var i = 0
        while i < n {
            guard isPrintableByte(p[i]) else {
                i += 1
                continue
            }
            var e = i + 1
            while e < n && isTextByte(p[e]) { e += 1 }
            if e - (i + 1) >= need { out.append(i..<e) }
            // A later start inside a run that was too short is shorter still.
            i = e
        }
        return out
    }

    /// Frames at the start of packed LSB bytes: NUL-terminated segments, a little-endian
    /// length prefix, and the printable prefix. Candidates shorter than `minLength` are left out.
    static func frameRanges(_ p: UnsafeBufferPointer<UInt8>, minLength: Int, into out: inout [RunCandidate]) {
        let n = p.count
        if n == 0 { return }
        var segStart = 0
        for i in 0..<n where p[i] == 0 {
            if i > segStart && i - segStart >= minLength { out.append(RunCandidate(range: segStart..<i, framed: true)) }
            segStart = i + 1
        }
        if n >= 4 {
            let length = Int(p[0]) | (Int(p[1]) << 8) | (Int(p[2]) << 16) | (Int(p[3]) << 24)
            if length >= 2 && length <= min(Layouts.maxMessageBytes, n - 4) && length >= minLength {
                out.append(RunCandidate(range: 4..<4 + length, framed: true))
            }
        }
        let limit = min(n, Layouts.maxMessageBytes)
        var e = 0
        while e < limit && isTextByte(p[e]) { e += 1 }
        if e > 0 && e >= minLength { out.append(RunCandidate(range: 0..<e, framed: false)) }
    }

    /// Prefix frames plus interior tokens and printable runs, in the reference order and
    /// with its de-duplication. `minLength` may be at most `minUnframedChars`: tokens and
    /// runs are never shorter, so dropping shorter frames cannot change what they are compared with.
    static func runCandidates(_ raw: [UInt8], minLength: Int, into out: inout [RunCandidate]) {
        out.removeAll(keepingCapacity: true)
        raw.withUnsafeBufferPointer { p in
            frameRanges(p, minLength: minLength, into: &out)
            let runs = runRanges(p)
            if runs.isEmpty { return }
            var seen = Set<ArraySlice<UInt8>>()
            for c in out where c.range.count >= Layouts.minUnframedChars { seen.insert(raw[c.range]) }
            var hasColon = false
            for b in p where b == 0x3A {
                hasColon = true
                break
            }
            if hasColon {
                for r in tokenRanges(p) where seen.insert(raw[r]).inserted {
                    out.append(RunCandidate(range: r, framed: true))
                }
            }
            for r in runs where seen.insert(raw[r]).inserted {
                out.append(RunCandidate(range: r, framed: false))
            }
        }
    }

    /// Return (payload, framed) candidates from packed LSB bytes: the frames only.
    public static func splitFrames(_ raw: [UInt8]) -> [(payload: [UInt8], framed: Bool)] {
        var ranges: [RunCandidate] = []
        raw.withUnsafeBufferPointer { frameRanges($0, minLength: 0, into: &ranges) }
        return ranges.map { (Array(raw[$0.range]), $0.framed) }
    }

    /// Prefix frames plus interior printable runs (a payload need not start at bit 0).
    public static func extractRunCandidates(_ raw: [UInt8]) -> [(payload: [UInt8], framed: Bool)] {
        var ranges: [RunCandidate] = []
        runCandidates(raw, minLength: 0, into: &ranges)
        return ranges.map { (Array(raw[$0.range]), $0.framed) }
    }
}
