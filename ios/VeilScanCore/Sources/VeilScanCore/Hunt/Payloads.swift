/// Inspect packed bitstreams for flags, zlib, file magics, known stego headers.
/// Port of `veilscan.hunt.payloads`.
public enum HuntPayloads {
    /// One thing `inspectPayload` saw in a stream.
    public struct Hit {
        /// "flags", "strings", "text", "magic", "openstego", "camouflage", or "zlib".
        public var kind: String
        public var flags: [String]
        public var text: String
        public var confidence: Double
        /// File kind of a "magic" hit.
        public var name: String?
        /// Byte offset in the stream of a "magic" or "zlib" hit.
        public var offset: Int?

        public init(
            kind: String, flags: [String], text: String, confidence: Double, name: String? = nil, offset: Int? = nil
        ) {
            self.kind = kind
            self.flags = flags
            self.text = text
            self.confidence = confidence
            self.name = name
            self.offset = offset
        }
    }

    static let magics: [(magic: [UInt8], name: String)] = [
        (HuntCarve.pngMagic, "png"),
        ([0xFF, 0xD8, 0xFF], "jpeg"),
        (HuntCarve.zipLocal, "zip"),
        (HuntCarve.pdfMagic, "pdf"),
        (HuntCarve.gzip, "gzip"),
        (HuntCarve.sevenZ, "7z"),
        (Array("GIF89a".utf8), "gif"),
        (Array("GIF87a".utf8), "gif"),
    ]

    static let zlibHeaders: [[UInt8]] = [[0x78, 0x01], [0x78, 0x9C], [0x78, 0xDA], HuntCarve.gzip]

    /// Only this much of a packed bitstream is inspected.
    public static let sampleBytes = 256 * 1024

    static func tryInflate(_ blob: [UInt8]) -> [UInt8]? {
        if blob.count < 8 { return nil }
        for format in [Inflate.Format.zlib, .raw, .gzip] {
            if let out = boundedInflate(blob, format: format, what: "bitstream zlib probe"), !out.isEmpty {
                return out
            }
        }
        return nil
    }

    /// Readable text at the very start of a bit stream, or nil.
    ///
    /// Noise gives 24 printable bytes in a row about once in 10**10 streams. A flat or periodic
    /// plane can give a long run of one or two characters, so the run must also hold ten
    /// different characters and read mostly as letters, digits, and spaces.
    public static func leadingText(_ sample: [UInt8]) -> String? {
        var n = 0
        let limit = min(sample.count, 4096)
        while n < limit {
            let b = sample[n]
            if !((b >= 0x20 && b <= 0x7E) || b == 0x09 || b == 0x0A || b == 0x0D) { break }
            n += 1
        }
        if n < 24 { return nil }
        var distinct = [Bool](repeating: false, count: 256)
        var kinds = 0
        var plain = 0
        for i in 0..<n {
            let b = sample[i]
            if !distinct[Int(b)] {
                distinct[Int(b)] = true
                kinds += 1
            }
            if b == 0x20 || (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) {
                plain += 1
            }
        }
        if kinds < 10 { return nil }
        if Double(plain) < 0.7 * Double(n) { return nil }
        return String(decoding: sample[0..<n], as: UTF8.self)
    }

    /// Every hit of a stream, in order.
    public static func inspectPayload(_ raw: [UInt8], _ cre: FlagPattern) -> [Hit] {
        var out: [Hit] = []
        inspectPayload(raw, cre) { hit in
            out.append(hit)
            return true
        }
        return out
    }

    /// Hands each hit to `body` as it is found. `body` returns false to stop, which also stops
    /// the inflate probes that later hits would have cost: the reference is a generator and its
    /// callers break out of it.
    public static func inspectPayload(_ raw: [UInt8], _ cre: FlagPattern, _ body: (Hit) -> Bool) {
        if raw.isEmpty { return }
        let sample = raw.count > sampleBytes ? Array(raw[0..<sampleBytes]) : raw
        var flags: [String] = []
        // Both flag paths need the flag pattern to match somewhere in the sample.
        // The cheap byte prefilter settles that for almost every noise stream.
        if cre.mayHoldFlag(sample) {
            flags = cre.findFlags(bytes: sample)
            if !flags.isEmpty {
                let text = sample.utf8Lossy().pyPrefix(4096)
                if !body(Hit(kind: "flags", flags: flags, text: text, confidence: 0.96)) { return }
            }
            for s in HuntStrings.extractStrings(sample, minLen: 8, limit: 80) {
                let hits = cre.findFlags(s)
                if !hits.isEmpty {
                    if !body(Hit(kind: "strings", flags: hits, text: s.pyPrefix(4096), confidence: 0.93)) { return }
                }
            }
        }

        if flags.isEmpty, let lead = leadingText(sample) {
            if !body(Hit(kind: "text", flags: [], text: lead, confidence: 0.85)) { return }
        }

        for (magic, name) in magics {
            let idx = sample.find(magic)
            if idx < 0 { continue }
            let blob = sample.slice(idx)
            switch name {
            case "zip":
                if !HuntArchives.zipHasEntries(blob) { continue }
            case "gzip":
                if tryInflate(blob.slice(0, 256 * 1024)) == nil { continue }
            case "png":
                if blob.count < 16 || !blob.hasBytes(Array("IHDR".utf8), at: 12) { continue }
            default:
                if idx != 0 { continue }
            }
            let hit = Hit(
                kind: "magic", flags: cre.findFlags(bytes: blob.slice(0, 4096)),
                text: "\(name) signature at bitstream offset \(idx)", confidence: 0.9, name: name, offset: idx)
            if !body(hit) { return }
        }

        let up = sample.asciiUppercased()
        if up.contains(bytes: Array("OPENSTEGO".utf8)) {
            if !body(Hit(kind: "openstego", flags: [], text: "OPENSTEGO header in bitstream", confidence: 0.88)) {
                return
            }
        }
        if up.contains(bytes: Array("CAMOUFLAGE".utf8)) {
            if !body(Hit(kind: "camouflage", flags: [], text: "CAMOUFLAGE header in bitstream", confidence: 0.88)) {
                return
            }
        }

        for header in zlibHeaders {
            let isGzip = header.count == 3
            var start = 0
            var found = 0
            while found < 3 {
                let idx = sample.find(header, from: start)
                if idx < 0 { break }
                start = idx + 1
                if idx > 64 && isGzip { continue }
                guard let inflated = tryInflate(sample.slice(idx, idx + 512 * 1024)) else { continue }
                found += 1
                let hits = cre.findFlags(bytes: inflated)
                let head = inflated.slice(0, 512)
                let preview = head.utf8String() ?? head.latin1String()
                let text = (!hits.isEmpty || preview.pyIsPrintable) ? preview : "inflated \(inflated.count) bytes"
                let hit = Hit(kind: "zlib", flags: hits, text: text, confidence: hits.isEmpty ? 0.7 : 0.94, offset: idx)
                if !body(hit) { return }
            }
        }
    }
}
