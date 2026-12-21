import Foundation

/// Trailing bytes and embedded-file carve. Port of `veilscan.hunt.carve`.
public enum HuntCarve {
    public static let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    public static let jpegMagic: [UInt8] = [0xFF, 0xD8]
    public static let zipLocal: [UInt8] = [0x50, 0x4B, 0x03, 0x04]
    public static let pdfMagic: [UInt8] = Array("%PDF".utf8)
    public static let rar4: [UInt8] = Array("Rar!".utf8) + [0x1A, 0x07, 0x00]
    public static let rar5: [UInt8] = Array("Rar!".utf8) + [0x1A, 0x07, 0x01, 0x00]
    public static let gzip: [UInt8] = [0x1F, 0x8B, 0x08]
    public static let sevenZ: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]
    public static let gif87: [UInt8] = Array("GIF87a".utf8)
    public static let gif89: [UInt8] = Array("GIF89a".utf8)
    public static let bzip2: [UInt8] = Array("BZh".utf8)
    public static let xz: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]

    /// Compressed streams that carve opens through `HuntArchives`.
    public static let streamKinds: Set<String> = ["gzip", "bzip2", "xz"]
    static let maxBadZipTries = 64

    public static let maxArtifact = 8 * 1024 * 1024

    public struct Hit {
        public var kind: String
        public var offset: Int
        public var length: Int
        public var payload: [UInt8]
        public var note: String
        public var innerFiles: [(name: String, data: [UInt8])]
        /// Notes from opening the payload, for example an encrypted member.
        public var memberNotes: [String]
    }

    /// `bytes.find` with the first byte located by `memchr`, for the many whole-file magic scans.
    static func fastFind(_ data: UnsafeBufferPointer<UInt8>, _ needle: [UInt8], from start: Int) -> Int {
        let n = data.count
        let m = needle.count
        if m == 0 || start < 0 || n - start < m { return m == 0 && start <= n ? max(0, start) : -1 }
        guard let base = data.baseAddress else { return -1 }
        let first = Int32(needle[0])
        let last = n - m
        var i = start
        while i <= last {
            guard let p = memchr(base + i, first, last - i + 1) else { return -1 }
            let at = base.distance(to: p.assumingMemoryBound(to: UInt8.self))
            var j = 1
            while j < m && base[at + j] == needle[j] { j += 1 }
            if j == m { return at }
            i = at + 1
        }
        return -1
    }

    static func fastFind(_ data: [UInt8], _ needle: [UInt8], from start: Int = 0) -> Int {
        data.withUnsafeBufferPointer { fastFind($0, needle, from: start) }
    }

    public static func pngIENDEnd(_ data: [UInt8]) -> Int? {
        if !data.starts(withBytes: pngMagic) { return nil }
        var pos = 8
        let n = data.count
        while pos + 8 <= n {
            let length = data.u32be(pos)
            if pos + 12 + length > n { return nil }
            let isEnd = data.hasBytes(Array("IEND".utf8), at: pos + 4)
            pos = pos + 12 + length
            if isEnd { return pos }
        }
        return nil
    }

    public static func jpegEOIEnd(_ data: [UInt8]) -> Int? {
        if !data.starts(withBytes: jpegMagic) { return nil }
        let n = data.count
        var i = n - 2
        while i >= 0 {
            if data[i] == 0xFF && data[i + 1] == 0xD9 { return i + 2 }
            i -= 1
        }
        return nil
    }

    public static func declaredEnd(_ data: [UInt8]) -> (kind: String?, end: Int?) {
        if let end = pngIENDEnd(data) { return ("png", end) }
        if let end = jpegEOIEnd(data) { return ("jpeg", end) }
        if data.starts(withBytes: Array("RIFF".utf8)) && data.count >= 8 {
            return ("riff", min(data.count, 8 + data.u32le(4)))
        }
        return (nil, nil)
    }

    /// (members, notes) of a zip under the active hunt budget.
    static func unzip(_ blob: [UInt8], _ wordlist: [[UInt8]]?) -> ([(name: String, data: [UInt8])], [String]) {
        let members = HuntArchives.expand(blob, kind: "zip", budget: HuntBudget.current, wordlist: wordlist)
        var files: [(name: String, data: [UInt8])] = []
        var notes: [String] = []
        for m in members {
            if !m.data.isEmpty || m.note == nil { files.append((m.name, m.data)) }
            if let note = m.note, !note.isEmpty { notes.append(note) }
        }
        return (files, notes)
    }

    // MARK: - Header validators

    static func validPNG(_ data: [UInt8], _ idx: Int) -> Bool {
        if idx + 33 > data.count { return false }
        if !data.hasBytes([0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52], at: idx + 8) { return false }
        let width = data.u32be(idx + 16)
        let height = data.u32be(idx + 20)
        let depth = data[idx + 24]
        let color = data[idx + 25]
        return width > 0 && width < (1 << 31) && height > 0 && height < (1 << 31)
            && [1, 2, 4, 8, 16].contains(depth) && [0, 2, 3, 4, 6].contains(color)
    }

    /// SOI, then well-formed header segments, then a frame header that parses.
    ///
    /// Three magic bytes match by chance about once per 16 MiB, so the frame header fields are
    /// checked too: precision, size, component count, and the segment length those imply.
    static func validJPEG(_ data: [UInt8], _ idx: Int) -> Bool {
        var i = idx + 2
        let n = data.count
        for _ in 0..<64 {
            if i + 4 > n || data[i] != 0xFF { return false }
            let marker = data[i + 1]
            let seglen = data.u16be(i + 2)
            if seglen < 2 || i + 2 + seglen > n { return false }
            if marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC {
                let body = i + 4
                if seglen - 2 < 6 { return false }
                let precision = data[body]
                let width = data.u16be(body + 3)
                let ncomp = Int(data[body + 5])
                if ![8, 12, 16].contains(precision) || width == 0 || !(1...4).contains(ncomp)
                    || seglen != 8 + 3 * ncomp
                {
                    return false
                }
                for c in 0..<ncomp {
                    let sampling = data[body + 7 + 3 * c]
                    let table = data[body + 8 + 3 * c]
                    let h = sampling >> 4
                    let v = sampling & 0x0F
                    if !(h >= 1 && h <= 4 && v >= 1 && v <= 4 && table <= 3) { return false }
                }
                return true
            }
            // Before the frame header only tables, comments, and APPn may appear.
            if !((marker >= 0xE0 && marker <= 0xEF) || marker == 0xDB || marker == 0xC4 || marker == 0xDD
                || marker == 0xFE)
            {
                return false
            }
            i += 2 + seglen
        }
        return false
    }

    static func validPDF(_ data: [UInt8], _ idx: Int) -> Bool {
        if idx + 8 > data.count { return false }
        if !data.hasBytes(Array("%PDF-".utf8), at: idx) { return false }
        let a = data[idx + 5]
        let c = data[idx + 7]
        return a >= 0x30 && a <= 0x39 && data[idx + 6] == 0x2E && c >= 0x30 && c <= 0x39
    }

    static func validGIF(_ data: [UInt8], _ idx: Int) -> Bool {
        if idx + 13 > data.count { return false }
        return data.u16le(idx + 6) > 0 && data.u16le(idx + 8) > 0
    }

    /// Header flags in range, and the deflate stream either ends cleanly or runs long.
    ///
    /// The reference decodes a window of 1 MiB. Decoding in place gives the same answer as
    /// long as the decoder stopped well inside that window, which a 64 KiB output cap makes
    /// the normal case; otherwise the window is copied out and decoded as the reference does.
    static func validGzip(_ data: [UInt8], _ idx: Int) -> Bool {
        if idx + 10 > data.count || data[idx + 3] & 0xE0 != 0 { return false }
        let window = 1 << 20
        var r = Inflate.decode(data, offset: idx, format: .gzip, limit: 65536)
        if data.count - idx > window && r.consumed > window - 4096 {
            r = Inflate.decode(data.slice(idx, idx + window), format: .gzip, limit: 65536)
        }
        if r.failed { return false }
        return !r.output.isEmpty && (r.finished || r.output.count >= 4096)
    }

    static func validBzip2(_ data: [UInt8], _ idx: Int) -> Bool {
        if idx + 10 > data.count { return false }
        let level = data[idx + 3]
        return level >= 0x31 && level <= 0x39 && data.hasBytes(HuntArchives.bzip2Block, at: idx + 4)
    }

    static func validXZ(_ data: [UInt8], _ idx: Int) -> Bool {
        if idx + 12 > data.count || data[idx + 6] != 0 || data[idx + 7] > 0x0F { return false }
        return Int(CRC32.checksum([data[idx + 6], data[idx + 7]])) == data.u32le(idx + 8)
    }

    static func validZipHeader(_ data: [UInt8], _ idx: Int) -> Bool {
        if idx + 30 > data.count { return false }
        let version = data.u16le(idx + 4)
        let method = data.u16le(idx + 8)
        let nlen = data.u16le(idx + 26)
        return (version & 0xFF) <= 63 && [0, 1, 6, 8, 9, 12, 14, 93, 95, 98, 99].contains(method) && nlen > 0
            && nlen <= 1024
    }

    static let magics: [(magic: [UInt8], label: String)] = [
        (pngMagic, "png"),
        ([0xFF, 0xD8, 0xFF], "jpeg"),
        (zipLocal, "zip"),
        (pdfMagic, "pdf"),
        (rar5, "rar"),
        (rar4, "rar"),
        (sevenZ, "7z"),
        (gzip, "gzip"),
        (bzip2, "bzip2"),
        (xz, "xz"),
        (gif89, "gif"),
        (gif87, "gif"),
    ]

    static func validator(_ label: String) -> (([UInt8], Int) -> Bool)? {
        switch label {
        case "png": return validPNG
        case "jpeg": return validJPEG
        case "zip": return validZipHeader
        case "pdf": return validPDF
        case "gzip": return validGzip
        case "bzip2": return validBzip2
        case "xz": return validXZ
        case "gif": return validGIF
        default: return nil
        }
    }

    static func skipOwnHeader(_ data: [UInt8], _ offset: Int, _ kind: String) -> Bool {
        if offset != 0 { return false }
        switch kind {
        case "png": return data.starts(withBytes: pngMagic)
        case "jpeg": return data.starts(withBytes: jpegMagic)
        case "gif": return data.starts(withBytes: gif87) || data.starts(withBytes: gif89)
        case "pdf": return data.starts(withBytes: Array("%PDF-".utf8))
        default: return false
        }
    }

    /// Trailing bytes plus embedded files whose header validates.
    ///
    /// A magic alone is not a hit: three bytes match by chance in any large file. What follows
    /// the magic has to parse as that format.
    public static func carve(_ data: [UInt8], ignoreSpans: [(Int, Int)] = [], wordlist: [[UInt8]]? = nil) -> [Hit] {
        var hits: [Hit] = []
        let n = data.count
        let (kind, end) = declaredEnd(data)
        if let end, end < n {
            let trail = data.slice(end)
            var inner: [(name: String, data: [UInt8])] = []
            var notes: [String] = []
            if fastFind(trail, zipLocal) >= 0 {
                (inner, notes) = unzip(trail, wordlist)
            }
            hits.append(
                Hit(
                    kind: inner.isEmpty ? "trailing" : "trailing-zip",
                    offset: end,
                    length: n - end,
                    payload: trail,
                    note: "\(n - end) bytes after \(kind ?? "declared") end (file is \(n))",
                    innerFiles: inner,
                    memberNotes: notes
                ))
        }

        struct Seen: Hashable {
            let label: String
            let offset: Int
        }
        var seenOff = Set<Seen>()
        // A trailing zip that opened already listed its members.
        var zipDone = hits.last?.kind == "trailing-zip"
        var badZip = 0
        let budget = HuntBudget.current
        let eofMark = Array("%%EOF".utf8)
        // Where the first `%%EOF` at or after the last PDF header sits: -1 once there is none,
        // -2 before the first search.
        var eofAt = -2
        var tried = 0
        scan: for (magic, label) in magics {
            let check = validator(label)
            var start = 0
            while true {
                let idx = fastFind(data, magic, from: start)
                if idx < 0 { break }
                start = idx + 1
                // A hostile file can hold a signature every few bytes. A cancelled run stops here.
                tried += 1
                if tried & 0xFF == 0 && budget.control.isCancelled() { break scan }
                if skipOwnHeader(data, idx, label) { continue }
                if ignoreSpans.contains(where: { $0.0 <= idx && idx < $0.1 }) { continue }
                if !seenOff.insert(Seen(label: label, offset: idx)).inserted { continue }
                if let check, !check(data, idx) { continue }
                if label == "pdf" {
                    // The header needs a `%%EOF` somewhere after it.
                    if eofAt != -1 && eofAt < idx { eofAt = fastFind(data, eofMark, from: idx) }
                    if eofAt < 0 { continue }
                }
                var inner: [(name: String, data: [UInt8])] = []
                var notes: [String] = []
                var whole = false
                if label == "zip" {
                    // A zip that opened owns every later local header up to the
                    // end of the data. They are its members, not new archives.
                    if zipDone || badZip >= maxBadZipTries { continue }
                    (inner, notes) = unzip(data.slice(idx), wordlist)
                    if inner.isEmpty && notes.isEmpty {
                        badZip += 1
                        continue
                    }
                    zipDone = true
                    whole = true
                } else if streamKinds.contains(label) {
                    let members = HuntArchives.expandStream(data, at: idx, kind: label, budget: budget)
                    inner = members.map { ($0.name, $0.data) }
                    notes = members.compactMap { ($0.note?.isEmpty ?? true) ? nil : $0.note }
                    if inner.isEmpty { continue }
                }
                let length = whole ? n - idx : min(n, idx + maxArtifact) - idx
                hits.append(
                    Hit(
                        kind: label,
                        offset: idx,
                        length: length,
                        payload: data.slice(idx, idx + min(length, maxArtifact)),
                        note: "\(label) signature at offset \(idx)",
                        innerFiles: inner,
                        memberNotes: notes
                    ))
            }
        }

        // A zip that opened owns the bytes after its first header. A signature in there is one
        // of its members, which is reported as a member, so nothing later is a separate hit. A
        // gzip, bzip2, or xz stream that expanded owns its compressed bytes: a magic in there is
        // a literal run, not a second file. An archive appended after such a stream still counts.
        let zips: Set<String> = ["zip", "trailing-zip"]
        let owners = zips.union(streamKinds)
        var first: Hit?
        for h in hits where owners.contains(h.kind) && !h.innerFiles.isEmpty {
            if first == nil || h.offset < first!.offset { first = h }
        }
        if let first {
            let firstIsZip = zips.contains(first.kind)
            let keep = firstIsZip ? zips : owners
            hits = hits.filter { h in
                h.offset <= first.offset || h.kind == "trailing" || (keep.contains(h.kind) && h.offset == first.offset)
                    || (!firstIsZip && owners.contains(h.kind))
            }
        }

        // Dedup trailing zip vs zip-at-same-offset
        var uniq: [Hit] = []
        var seen = Set<Seen>()
        for h in hits where seen.insert(Seen(label: h.kind, offset: h.offset)).inserted {
            uniq.append(h)
        }
        return uniq
    }
}
