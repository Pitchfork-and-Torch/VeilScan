import Foundation

/// Decode ladder: undo common text encodings until a flag shows, or give up.
///
/// A ladder result is reported only when the flag pattern matches after at least one step, or
/// when the decoded bytes are a known file kind that the caller can hunt. There is no "reads
/// like language" acceptance, so a clean file cannot produce a finding here.
/// Port of `veilscan.hunt.transforms`.
public enum HuntTransforms {
    public struct Decoded {
        public var data: [UInt8]
        public var chain: [String]
        public var flags: [String]
    }

    static let ciphers = ["rot13", "rot47", "reverse"]
    static let minEncoded = 8
    static let maxTokens = 8
    public static let xorBytes = 64 * 1024

    /// Kinds worth a nested hunt when decoded bytes turn out to be a file.
    static let fileKinds: Set<String> = [
        "png", "jpeg", "gif", "webp", "tiff", "wav", "pdf", "flac", "zip", "gzip", "bzip2", "xz", "tar",
    ]

    // MARK: - Byte classes

    @inline(__always) static func isSpace(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
    @inline(__always) static func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
    @inline(__always) static func isUpper(_ b: UInt8) -> Bool { b >= 0x41 && b <= 0x5A }
    @inline(__always) static func isLower(_ b: UInt8) -> Bool { b >= 0x61 && b <= 0x7A }
    @inline(__always) static func isAlnum(_ b: UInt8) -> Bool { isDigit(b) || isUpper(b) || isLower(b) }
    @inline(__always) static func isHex(_ b: UInt8) -> Bool {
        isDigit(b) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
    }
    @inline(__always) static func hexValue(_ b: UInt8) -> UInt8 {
        isDigit(b) ? b - 0x30 : (b | 0x20) - 0x61 + 10
    }

    static func withoutSpace(_ raw: [UInt8]) -> [UInt8] {
        raw.filter { !isSpace($0) }
    }

    /// Length of the body once trailing `=` are dropped.
    static func bodyLength(_ text: [UInt8]) -> Int {
        var n = text.count
        while n > 0 && text[n - 1] == 0x3D { n -= 1 }
        return n
    }

    /// `^[alphabet]+={0,maxPad}$`.
    static func matches(_ text: [UInt8], maxPad: Int, _ alphabet: (UInt8) -> Bool) -> Bool {
        let body = bodyLength(text)
        if body == 0 || text.count - body > maxPad { return false }
        for i in 0..<body where !alphabet(text[i]) { return false }
        return true
    }

    static func isB64(_ text: [UInt8]) -> Bool {
        matches(text, maxPad: 2) { isAlnum($0) || $0 == 0x2B || $0 == 0x2F }
    }

    static func isB64URL(_ text: [UInt8]) -> Bool {
        matches(text, maxPad: 2) { isAlnum($0) || $0 == 0x5F || $0 == 0x2D }
    }

    static func isB32(_ text: [UInt8]) -> Bool {
        matches(text, maxPad: 6) { isUpper($0) || isLower($0) || ($0 >= 0x32 && $0 <= 0x37) }
    }

    static func isAllHex(_ text: [UInt8]) -> Bool {
        if text.isEmpty { return false }
        for b in text where !isHex(b) { return false }
        return true
    }

    /// Python `bytes.isupper()` over the first `count` bytes.
    static func isUpperText(_ text: [UInt8], count: Int) -> Bool {
        var cased = false
        for i in 0..<count {
            if isLower(text[i]) { return false }
            if isUpper(text[i]) { cased = true }
        }
        return cased
    }

    /// At most a tenth of the bytes fall outside printable ASCII, tab, and line ends.
    static func printable(_ data: [UInt8]) -> Bool {
        if data.isEmpty { return false }
        var other = 0
        for b in data where !((b >= 0x20 && b <= 0x7E) || b == 0x09 || b == 0x0A || b == 0x0D) { other += 1 }
        return Double(other) / Double(data.count) <= 0.1
    }

    // MARK: - Decoders

    static func b64(_ text: [UInt8]) -> [UInt8]? {
        let n = bodyLength(text)
        if n < minEncoded || n % 4 == 1 { return nil }
        var out = [UInt8]()
        out.reserveCapacity(n / 4 * 3 + 3)
        var acc: UInt32 = 0
        var bits = 0
        for i in 0..<n {
            let c = text[i]
            let v: UInt32
            switch c {
            case 0x41...0x5A: v = UInt32(c - 0x41)
            case 0x61...0x7A: v = UInt32(c - 0x61) + 26
            case 0x30...0x39: v = UInt32(c - 0x30) + 52
            case 0x2B, 0x2D: v = 62
            case 0x2F, 0x5F: v = 63
            default: return nil
            }
            acc = (acc << 6) | v
            bits += 6
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((acc >> UInt32(bits)) & 0xFF))
            }
        }
        return out
    }

    static func b32(_ text: [UInt8]) -> [UInt8]? {
        let n = bodyLength(text)
        let rem = n % 8
        if n < minEncoded || rem == 1 || rem == 3 || rem == 6 { return nil }
        var out = [UInt8]()
        out.reserveCapacity(n * 5 / 8 + 5)
        var acc: UInt64 = 0
        var bits = 0
        for i in 0..<n {
            let c = text[i]
            let v: UInt64
            switch c {
            case 0x41...0x5A: v = UInt64(c - 0x41)
            case 0x61...0x7A: v = UInt64(c - 0x61)
            case 0x32...0x37: v = UInt64(c - 0x32) + 26
            default: return nil
            }
            acc = (acc << 5) | v
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((acc >> UInt64(bits)) & 0xFF))
                acc &= (1 << UInt64(bits)) - 1
            }
        }
        return out
    }

    static let b85Table: [Int] = {
        var table = [Int](repeating: -1, count: 256)
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~".utf8)
        for (i, c) in alphabet.enumerated() { table[Int(c)] = i }
        return table
    }()

    /// Python `base64.b85decode`. Nil where the reference raises.
    static func b85decode(_ text: [UInt8]) -> [UInt8]? {
        let padding = (5 - text.count % 5) % 5
        let padded = text + [UInt8](repeating: 0x7E, count: padding)
        var out = [UInt8]()
        out.reserveCapacity(padded.count / 5 * 4)
        var i = 0
        while i < padded.count {
            var acc: UInt64 = 0
            for j in 0..<5 {
                let v = b85Table[Int(padded[i + j])]
                if v < 0 { return nil }
                acc = acc * 85 + UInt64(v)
            }
            if acc > 0xFFFF_FFFF { return nil }
            out.append(UInt8(acc >> 24))
            out.append(UInt8((acc >> 16) & 0xFF))
            out.append(UInt8((acc >> 8) & 0xFF))
            out.append(UInt8(acc & 0xFF))
            i += 5
        }
        if padding > 0 { out.removeLast(padding) }
        return out
    }

    /// Python `base64.a85decode(text, adobe=adobe)`. Nil where the reference raises.
    static func a85decode(_ text: [UInt8], adobe: Bool = false) -> [UInt8]? {
        var body = text[...]
        if adobe {
            if !(text.count >= 2 && text[text.count - 2] == 0x7E && text[text.count - 1] == 0x3E) { return nil }
            if text.count >= 2 && text[0] == 0x3C && text[1] == 0x7E {
                // "<~>" overlaps its own markers; Python's slice [2:-2] is then empty.
                body = text.count >= 4 ? text[2..<(text.count - 2)] : text[0..<0]
            } else {
                body = text[0..<(text.count - 2)]
            }
        }
        var out = [UInt8]()
        out.reserveCapacity(body.count / 5 * 4 + 4)
        var curr: UInt64 = 0
        var held = 0
        func step(_ x: UInt8) -> Bool {
            if x >= 0x21 && x <= 0x75 {
                curr = curr * 85 + UInt64(x - 33)
                held += 1
                if held == 5 {
                    if curr > 0xFFFF_FFFF { return false }
                    out.append(UInt8(curr >> 24))
                    out.append(UInt8((curr >> 16) & 0xFF))
                    out.append(UInt8((curr >> 8) & 0xFF))
                    out.append(UInt8(curr & 0xFF))
                    curr = 0
                    held = 0
                }
            } else if x == 0x7A {
                if held > 0 { return false }
                out.append(contentsOf: [0, 0, 0, 0])
            } else if x == 0x20 || x == 0x09 || x == 0x0A || x == 0x0D || x == 0x0B {
                return true
            } else {
                return false
            }
            return true
        }
        for x in body where !step(x) { return nil }
        for _ in 0..<4 where !step(0x75) { return nil }
        let padding = 4 - held
        if padding > 0 {
            // Python's `result[:-padding]` is empty when the result is shorter than the padding.
            out.removeLast(min(padding, out.count))
        }
        return out
    }

    static func b85(_ text: [UInt8]) -> [(String, [UInt8])] {
        var out: [(String, [UInt8])] = []
        if text.count < 10 || text.contains(0x20) { return out }
        let n = text.count
        if text[0] == 0x3C && text[1] == 0x7E && text[n - 2] == 0x7E && text[n - 1] == 0x3E {
            if let dec = a85decode(text, adobe: true) { out.append(("ascii85", dec)) }
            return out
        }
        if let dec = b85decode(text) { out.append(("base85", dec)) }
        if let dec = a85decode(text) { out.append(("ascii85", dec)) }
        return out
    }

    static func hex(_ text: [UInt8]) -> [UInt8]? {
        // Drops `0x`, `\x`, whitespace, and the separators : , ; -
        var body = [UInt8]()
        body.reserveCapacity(text.count)
        var i = 0
        let n = text.count
        while i < n {
            let c = text[i]
            if i + 1 < n && text[i + 1] == 0x78 && (c == 0x30 || c == 0x5C) {
                i += 2
            } else if isSpace(c) || c == 0x3A || c == 0x2C || c == 0x3B || c == 0x2D {
                i += 1
            } else {
                body.append(c)
                i += 1
            }
        }
        if body.count < minEncoded || body.count % 2 != 0 || !isAllHex(body) { return nil }
        var out = [UInt8](repeating: 0, count: body.count / 2)
        for k in 0..<out.count {
            out[k] = (hexValue(body[2 * k]) << 4) | hexValue(body[2 * k + 1])
        }
        return out
    }

    static func binary(_ text: [UInt8]) -> [UInt8]? {
        let body = withoutSpace(text)
        if body.count < 32 || body.count % 8 != 0 { return nil }
        for b in body where b != 0x30 && b != 0x31 { return nil }
        var out = [UInt8](repeating: 0, count: body.count / 8)
        for k in 0..<out.count {
            var v: UInt8 = 0
            for j in 0..<8 { v = (v << 1) | (body[8 * k + j] & 1) }
            out[k] = v
        }
        return out
    }

    /// At least four numbers of one to three digits, separated by runs of space, comma, or semicolon.
    static func decimal(_ text: [UInt8]) -> [UInt8]? {
        let body = text.pyStripASCII()
        let n = body.count
        var values: [Int] = []
        var i = 0
        func number() -> Bool {
            let start = i
            var v = 0
            while i < n && isDigit(body[i]) && i - start < 3 {
                v = v * 10 + Int(body[i] - 0x30)
                i += 1
            }
            if i == start { return false }
            values.append(v)
            return true
        }
        if !number() { return nil }
        while i < n {
            let start = i
            while i < n && (body[i] == 0x20 || body[i] == 0x2C || body[i] == 0x3B) { i += 1 }
            if i == start || !number() { return nil }
        }
        if values.count < 4 { return nil }
        for v in values where v > 255 { return nil }
        return values.map { UInt8($0) }
    }

    /// Python `urllib.parse.unquote_to_bytes`, for text with at least two `%XX` escapes.
    static func url(_ text: [UInt8]) -> [UInt8]? {
        let n = text.count
        var escapes = 0
        var i = 0
        while i + 2 < n {
            if text[i] == 0x25 && isHex(text[i + 1]) && isHex(text[i + 2]) {
                escapes += 1
                i += 3
            } else {
                i += 1
            }
        }
        if escapes < 2 { return nil }
        var out = [UInt8]()
        out.reserveCapacity(n)
        i = 0
        while i < n {
            if text[i] == 0x25 && i + 2 < n && isHex(text[i + 1]) && isHex(text[i + 2]) {
                out.append((hexValue(text[i + 1]) << 4) | hexValue(text[i + 2]))
                i += 3
            } else {
                out.append(text[i])
                i += 1
            }
        }
        return out == text ? nil : out
    }

    /// Every decoder whose alphabet fits the whole buffer.
    public static func structural(_ raw: [UInt8]) -> [(String, [UInt8])] {
        var out: [(String, [UInt8])] = []
        let text = withoutSpace(raw)
        if text.isEmpty { return out }
        if let dec = hex(raw), !dec.isEmpty { out.append(("hex", dec)) }
        if let dec = binary(raw), !dec.isEmpty { out.append(("binary", dec)) }
        if let dec = decimal(raw), !dec.isEmpty { out.append(("decimal", dec)) }
        if isB32(text)
            && (isUpperText(text, count: text.count) || isUpperText(text, count: bodyLength(text))
                || text[text.count - 1] == 0x3D)
        {
            if let dec = b32(text), !dec.isEmpty { out.append(("base32", dec)) }
        }
        if isB64(text) || isB64URL(text) {
            if let dec = b64(text), !dec.isEmpty { out.append(("base64", dec)) }
        }
        if let dec = url(raw.pyStripASCII()), !dec.isEmpty { out.append(("url", dec)) }
        out.append(contentsOf: b85(text))
        return out
    }

    /// Encoded runs inside a longer text, for example `note: RkxBR3s...`.
    public static func tokens(_ raw: [UInt8]) -> [(String, [UInt8])] {
        var out: [(String, [UInt8])] = []
        let whole = raw.pyStripASCII()
        let n = raw.count
        var i = 0
        while i < n {
            let c = raw[i]
            if !(isAlnum(c) || c == 0x2B || c == 0x2F || c == 0x5F || c == 0x2D) {
                i += 1
                continue
            }
            let start = i
            while i < n, isAlnum(raw[i]) || raw[i] == 0x2B || raw[i] == 0x2F || raw[i] == 0x5F || raw[i] == 0x2D {
                i += 1
            }
            if i - start < 16 { continue }
            var pad = 0
            while pad < 2 && i < n && raw[i] == 0x3D {
                i += 1
                pad += 1
            }
            let token = Array(raw[start..<i])
            if token == whole { continue }
            for (name, dec) in structural(token) where name == "base64" || name == "base32" || name == "hex" {
                out.append((name, dec))
            }
            if out.count >= maxTokens { break }
        }
        return out
    }

    public static func cipher(_ name: String, _ raw: [UInt8]) -> [UInt8] {
        switch name {
        case "rot13":
            return raw.map { b in
                if isUpper(b) { return (b - 0x41 + 13) % 26 + 0x41 }
                if isLower(b) { return (b - 0x61 + 13) % 26 + 0x61 }
                return b
            }
        case "rot47":
            return raw.map { b in
                b >= 33 && b <= 126 ? 33 + UInt8((Int(b) - 33 + 47) % 94) : b
            }
        default:
            return raw.reversed()
        }
    }

    /// True when a whole printable run is base64, base32, or hex shaped and long enough to matter.
    public static func encodedShape(_ text: String) -> Bool {
        if text.unicodeScalars.count < 16 { return false }
        // Python `text.encode("ascii", "ignore")`.
        var raw = [UInt8]()
        for u in text.unicodeScalars where u.value < 0x80 { raw.append(UInt8(u.value)) }
        // The reference patterns end in `$`, which also matches before one final line feed.
        let line = raw.last == 0x0A ? Array(raw.dropLast()) : raw
        if isAllHex(line) && raw.count % 2 == 0 { return true }
        if isB32(line) && isUpperText(raw, count: bodyLength(raw)) && raw.count % 8 == 0 { return true }
        // Base64 of text always mixes case or digits. A plain word does not.
        if (isB64(line) || isB64URL(line)) && raw.count % 4 == 0 {
            var lower = false
            var upper = false
            var digit = false
            for u in text.unicodeScalars {
                let p = u.properties
                if p.isLowercase { lower = true }
                if p.isUppercase { upper = true }
                if PyChar.isDigit(u) { digit = true }
            }
            return (lower ? 1 : 0) + (upper ? 1 : 0) + (digit ? 1 : 0) >= 2
        }
        return false
    }

    // MARK: - Ladder

    /// Breadth-first decode of `raw`. Returns flag-bearing results and decoded files.
    ///
    /// Structural decoders (base64, base32, base85, hex, binary, decimal, URL) go first at each
    /// level. The ciphers (ROT13, ROT47, reverse) never repeat in a chain and are tried at most
    /// twice per chain.
    public static func ladder(_ raw: [UInt8], _ cre: FlagPattern, maxDepth: Int = 3, maxNodes: Int = 64) -> [Decoded] {
        var out: [Decoded] = []
        if raw.count < 4 { return out }
        var seen: Set<[UInt8]> = [raw]
        var seenFlags = Set<String>()
        var queue: [([UInt8], [String])] = [(raw, [])]
        var nodes = 0
        var head = 0
        while head < queue.count && nodes < maxNodes {
            let (data, chain) = queue[head]
            head += 1
            var steps = structural(data)
            if printable(data) {
                steps.append(contentsOf: tokens(data))
                let used = chain.filter { ciphers.contains($0) }
                if used.count < 2 {
                    for name in ciphers where !used.contains(name) && chain.last != name {
                        steps.append((name, cipher(name, data)))
                    }
                }
            }
            for (name, dec) in steps {
                if nodes >= maxNodes { break }
                if dec.count < 4 || seen.contains(dec) { continue }
                seen.insert(dec)
                nodes += 1
                let newChain = chain + [name]
                let flags = cre.findFlags(bytes: dec)
                if !flags.isEmpty {
                    let fresh = flags.filter { !seenFlags.contains($0) }
                    if !fresh.isEmpty {
                        seenFlags.formUnion(fresh)
                        out.append(Decoded(data: dec, chain: newChain, flags: fresh))
                    }
                    continue
                }
                if !ciphers.contains(name) && !printable(dec) {
                    if fileKinds.contains(Container.sniffKind(dec)) {
                        out.append(Decoded(data: dec, chain: newChain, flags: []))
                    }
                    continue
                }
                if newChain.count < maxDepth {
                    queue.append((dec, newChain))
                }
            }
        }
        return out
    }

    /// Single-byte XOR over the start of a raw buffer. One result per key that shows a flag.
    public static func xorScan(_ raw: [UInt8], _ cre: FlagPattern, limit: Int = xorBytes) -> [Decoded] {
        var out: [Decoded] = []
        let sample = raw.slice(0, limit)
        if sample.count < 6 { return out }
        // With the default pattern a flag needs "{", so a key is worth decoding only when the
        // sample holds the byte that XORs to it. This is the prefilter of the reference, applied
        // before the buffer is built.
        var present = [Bool](repeating: false, count: 256)
        for b in sample { present[Int(b)] = true }
        var seen = Set<String>()
        var dec = [UInt8](repeating: 0, count: sample.count)
        for key in 1..<256 {
            if cre.isDefault && !present[0x7B ^ key] { continue }
            let k = UInt8(key)
            for i in 0..<sample.count { dec[i] = sample[i] ^ k }
            let flags = cre.findFlags(bytes: dec).filter { !seen.contains($0) }
            if !flags.isEmpty {
                seen.formUnion(flags)
                out.append(Decoded(data: dec, chain: [String(format: "xor:0x%02x", key)], flags: flags))
            }
        }
        return out
    }
}
