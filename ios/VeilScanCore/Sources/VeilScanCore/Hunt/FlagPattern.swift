import Foundation

/// Flag harvest. Port of `veilscan.hunt.flags`.
public final class FlagPattern: @unchecked Sendable {
    public static let defaultSource = #"(?:FLAG|CTF|PICOCTF|HTB|THM|picoCTF|flag|ctf)\{[^\r\n]{1,256}?\}"#

    // Python's re.IGNORECASE lets U+0130 and U+0131 match the letter i; ICU does not.
    // Without this a token such as "p\u{131}coCTF{x}" would be read as the flag "CTF{x}",
    // where the reference matches the whole token and drops it as not printable.
    private static let defaultCompiled = defaultSource
        .replacingOccurrences(of: "PICOCTF", with: #"P[I\u0130\u0131]COCTF"#)
        .replacingOccurrences(of: "picoCTF", with: #"p[i\u0130\u0131]coCTF"#)

    public static let `default` = FlagPattern(
        regex: try! NSRegularExpression(pattern: defaultCompiled, options: [.caseInsensitive]), isDefault: true)

    // Every default-pattern match holds one of these once lowercased.
    // PICOCTF{ and picoCTF{ end in ctf{.
    private static let needles: [[UInt8]] = [
        Array("flag{".utf8), Array("ctf{".utf8), Array("htb{".utf8), Array("thm{".utf8),
    ]

    public let regex: NSRegularExpression
    public let isDefault: Bool

    private init(regex: NSRegularExpression, isDefault: Bool) {
        self.regex = regex
        self.isDefault = isDefault
    }

    /// `compile_flag_re`: nil or empty gives the default pattern. Throws on a pattern that does not compile.
    public static func compile(_ pattern: String?) throws -> FlagPattern {
        guard let pattern, !pattern.isEmpty else { return .default }
        return FlagPattern(
            regex: try NSRegularExpression(pattern: pattern, options: [.caseInsensitive]), isDefault: false)
    }

    /// False only when the pattern cannot match in `data`. Exact for the default pattern;
    /// a custom pattern always returns true.
    public func mayHoldFlag(_ data: [UInt8]) -> Bool {
        if !isDefault { return true }
        return data.withUnsafeBufferPointer { buf -> Bool in
            let n = buf.count
            var i = 0
            while i < n {
                if buf[i] == 0x7B {
                    for needle in FlagPattern.needles {
                        let k = needle.count - 1
                        if i < k { continue }
                        var ok = true
                        var j = 0
                        while j < k {
                            var b = buf[i - k + j]
                            if b >= 0x41 && b <= 0x5A { b += 32 }
                            if b != needle[j] {
                                ok = false
                                break
                            }
                            j += 1
                        }
                        if ok { return true }
                    }
                }
                i += 1
            }
            return false
        }
    }

    /// `find_flags`: unique matches in order, printable ASCII only.
    public func findFlags(_ text: String) -> [String] {
        if text.isEmpty { return [] }
        if isDefault && !text.utf8.contains(0x7B) { return [] }
        let ns = text as NSString
        var out: [String] = []
        var seen = Set<String>()
        for m in regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) {
            let g = ns.substring(with: m.range)
            if g.unicodeScalars.contains(where: { $0.value < 32 || $0.value > 126 }) { continue }
            if seen.insert(g).inserted { out.append(g) }
        }
        return out
    }

    /// `find_flags_bytes`: UTF-8 when the bytes are valid, Latin-1 otherwise.
    public func findFlags(bytes data: [UInt8]) -> [String] {
        if data.isEmpty || !mayHoldFlag(data) { return [] }
        return findFlags(data.utf8String() ?? data.latin1String())
    }
}
