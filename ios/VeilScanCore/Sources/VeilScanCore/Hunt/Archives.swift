/// Open zip, gzip, bzip2, xz, and tar in memory under the hunt budget.
///
/// Member names are labels. Nothing here writes a file, so a member called "../../x" is only
/// ever a string in a report. Port of `veilscan.hunt.archives`.
public enum HuntArchives {
    public static let zipLocal: [UInt8] = [0x50, 0x4B, 0x03, 0x04]
    public static let gzipMagic: [UInt8] = [0x1F, 0x8B, 0x08]
    public static let bzip2Magic: [UInt8] = Array("BZh".utf8)
    public static let bzip2Block: [UInt8] = Array("1AY&SY".utf8)
    public static let xzMagic: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]

    static let maxPasswords = 64

    public struct Member {
        public var name: String
        public var data: [UInt8]
        public var note: String?

        public init(name: String, data: [UInt8], note: String? = nil) {
            self.name = name
            self.data = data
            self.note = note
        }
    }

    static func safeName(_ name: String) -> String {
        (name.isEmpty ? "unnamed" : name).pyPrefix(200)
    }

    /// Passwords of a word list, one per line: stripped, unique, in order, at most 64.
    /// The reference reads them from a file; here the caller hands over the text.
    public static func passwords(fromWordlist text: String) -> [[UInt8]] {
        var out: [[UInt8]] = []
        var seen = Set<[UInt8]>()
        for line in pySplitLines(text) {
            let pw = Array(line.pyStrip().utf8)
            if !pw.isEmpty && seen.insert(pw).inserted { out.append(pw) }
            if out.count >= maxPasswords { break }
        }
        return out
    }

    /// Python `str.splitlines()`.
    static func pySplitLines(_ text: String) -> [String] {
        var out: [String] = []
        var line = String.UnicodeScalarView()
        var pending = false
        var previousCR = false
        for u in text.unicodeScalars {
            if previousCR && u.value == 0x0A {
                previousCR = false
                continue
            }
            previousCR = false
            switch u.value {
            case 0x0A, 0x0B, 0x0C, 0x0D, 0x1C, 0x1D, 0x1E, 0x85, 0x2028, 0x2029:
                out.append(String(line))
                line = String.UnicodeScalarView()
                pending = false
                previousCR = u.value == 0x0D
            default:
                line.append(u)
                pending = true
            }
        }
        if pending { out.append(String(line)) }
        return out
    }

    /// The cap that a stream of more than `room` bytes ran into, recorded as a skip.
    static func skipOverRoom(_ budget: HuntBudget, _ what: String, room: Int) {
        if room < budget.maxInflateBytes {
            budget.skip(what, "total inflate cap \(budget.maxTotalInflate) bytes")
        } else {
            budget.skip(what, "inflate cap \(budget.maxInflateBytes) bytes per stream")
        }
    }

    // MARK: - zip

    /// Read a member to its end under the budget. Nil at a cap, which is recorded as a skip,
    /// and where the reference raises.
    static func readMember(_ stream: MemberStream, _ budget: HuntBudget, _ what: String) -> (data: [UInt8]?, raised: Bool) {
        let room = budget.inflateRoom()
        if room <= 0 {
            budget.skip(what, "total inflate cap \(budget.maxTotalInflate) bytes")
            return (nil, false)
        }
        switch readCapped(stream, room: room) {
        case .data(let raw):
            budget.inflated += raw.count
            return (raw, false)
        case .overLimit:
            skipOverRoom(budget, what, room: room)
            return (nil, false)
        case .failed:
            return (nil, true)
        }
    }

    static func zipMembers(_ blob: [UInt8], _ budget: HuntBudget, _ wordlist: [[UInt8]]?) -> [Member] {
        guard let zip = ZipArchive(blob) else { return zipLocalMembers(blob, budget) }
        var out: [Member] = []
        var entries = zip.entries.filter { !$0.isDirectory }
        if entries.count > budget.maxMembers {
            budget.skip("zip members", "member cap \(budget.maxMembers) of \(entries.count)")
            entries = Array(entries.prefix(budget.maxMembers))
        }
        let passwords = wordlist ?? []
        for entry in entries {
            let name = safeName(entry.name)
            let what = "zip member \(name)"
            if entry.isEncrypted {
                var raw: [UInt8]?
                var used: [UInt8] = []
                for pw in passwords {
                    guard let stream = try? zip.open(entry, password: pw) else { continue }
                    let read = readMember(stream, budget, what)
                    if read.raised { continue }
                    // A member that opened but ran into a cap ends the search.
                    raw = read.data
                    used = pw
                    break
                }
                if let raw {
                    let shown = PyRepr.string(used.utf8Lossy())
                    out.append(Member(name: name, data: raw, note: "encrypted zip member \(name) opened with wordlist password \(shown)"))
                } else {
                    let hint = passwords.isEmpty ? "pass --wordlist to try passwords" : "no wordlist password opened it"
                    out.append(Member(name: name, data: [], note: "encrypted zip member \(name): \(hint)"))
                }
                continue
            }
            guard let stream = try? zip.open(entry) else { continue }
            guard let raw = readMember(stream, budget, what).data else { continue }
            out.append(Member(name: name, data: raw))
        }
        return out
    }

    /// Members read from local file headers when the central directory is gone.
    static func zipLocalMembers(_ blob: [UInt8], _ budget: HuntBudget) -> [Member] {
        var out: [Member] = []
        var pos = 0
        let n = blob.count
        while pos + 30 <= n && blob.hasBytes(zipLocal, at: pos) && out.count < budget.maxMembers {
            let bits = blob.u16le(pos + 6)
            let method = blob.u16le(pos + 8)
            let csize = blob.u32le(pos + 18)
            let nlen = blob.u16le(pos + 26)
            let xlen = blob.u16le(pos + 28)
            let start = pos + 30 + nlen + xlen
            if nlen == 0 || nlen > 1024 || start > n || bits & 0x1 != 0 { break }
            let name = safeName(blob.slice(pos + 30, pos + 30 + nlen).utf8Lossy())
            let raw: [UInt8]
            let used: Int
            if method == 0 {
                if csize == 0 || start + csize > n { break }
                raw = blob.slice(start, start + csize)
                used = csize
            } else if method == 8 {
                let room = budget.inflateRoom()
                if room <= 0 {
                    budget.skip("zip member \(name)", "total inflate cap \(budget.maxTotalInflate) bytes")
                    break
                }
                let r = Inflate.decode(blob, offset: start, format: .raw, limit: room == Int.max ? nil : room + 1)
                if r.failed { break }
                if r.output.count > room {
                    budget.skip("zip member \(name)", "inflate cap \(budget.maxInflateBytes) bytes per stream")
                    break
                }
                if !r.finished { break }
                budget.inflated += r.output.count
                raw = r.output
                used = r.consumed
            } else {
                break
            }
            out.append(Member(name: name, data: raw, note: "read from the local header; the zip has no usable central directory"))
            pos = start + used
            if bits & 0x8 != 0 {
                // Optional data descriptor, with or without its signature.
                if blob.hasBytes([0x50, 0x4B, 0x07, 0x08], at: pos) {
                    pos += 16
                } else if blob.hasBytes(zipLocal, at: pos + 12) {
                    pos += 12
                }
            }
        }
        return out
    }

    // MARK: - gzip

    static func gzipName(_ blob: [UInt8], at offset: Int = 0) -> String {
        let n = blob.count
        if n - offset < 10 { return "stream" }
        let flags = blob[offset + 3]
        var pos = offset + 10
        if flags & 0x04 != 0 {
            if pos + 2 > n { return "stream" }
            pos += 2 + blob.u16le(pos)
        }
        if flags & 0x08 != 0 {
            let end = blob.find([0], from: pos)
            if end >= 0 && end - pos <= 255 {
                let name = blob.slice(pos, end).latin1String().pyStrip()
                if !name.isEmpty { return safeName(name) }
            }
        }
        return "stream"
    }

    /// The gzip stream that starts at `offset`.
    static func gzipMembers(_ blob: [UInt8], _ budget: HuntBudget, at offset: Int = 0) -> [Member] {
        let room = budget.inflateRoom()
        if room <= 0 {
            budget.skip("gzip stream", "total inflate cap \(budget.maxTotalInflate) bytes")
            return []
        }
        let r = Inflate.decode(blob, offset: offset, format: .gzip, limit: room == Int.max ? nil : room + 1)
        if r.failed { return [] }
        if r.output.count > room {
            budget.skip("gzip stream", "inflate cap \(budget.maxInflateBytes) bytes per stream")
            return []
        }
        if r.output.isEmpty { return [] }
        budget.inflated += r.output.count
        let note = r.finished ? nil : "gzip stream is cut short; the readable part is kept"
        return [Member(name: gzipName(blob, at: offset), data: r.output, note: note)]
    }

    // MARK: - bzip2 and xz

    /// One compressed stream, decoded with a cap one byte past the room that is left.
    static func streamMembers(_ budget: HuntBudget, _ what: String, decode: (Int?) -> CodecResult) -> [Member] {
        let room = budget.inflateRoom()
        if room <= 0 {
            budget.skip(what, "total inflate cap \(budget.maxTotalInflate) bytes")
            return []
        }
        let r = decode(room == Int.max ? nil : room + 1)
        if r.failed { return [] }
        if r.output.count > room {
            budget.skip(what, "inflate cap \(budget.maxInflateBytes) bytes per stream")
            return []
        }
        if r.output.isEmpty { return [] }
        budget.inflated += r.output.count
        let note = r.finished ? nil : "\(what) is cut short; the readable part is kept"
        return [Member(name: "stream", data: r.output, note: note)]
    }

    static func codecMembers(
        _ blob: [UInt8], _ budget: HuntBudget, at offset: Int, what: String,
        open: ([UInt8], Int) -> StreamDecompressor
    ) -> [Member] {
        streamMembers(budget, what) { limit in
            let engine = open(blob, offset)
            guard let out = try? engine.decompress(upTo: blob.count, maxLength: limit) else {
                return CodecResult(output: [], finished: false, failed: true, overLimit: false, consumed: 0)
            }
            return CodecResult(output: out, finished: engine.eof, failed: false, overLimit: false, consumed: 0)
        }
    }

    static func bzip2Members(_ blob: [UInt8], _ budget: HuntBudget, at offset: Int = 0) -> [Member] {
        codecMembers(blob, budget, at: offset, what: "bzip2 stream") { Bzip2Decompressor($0, start: $1) }
    }

    static func xzMembers(_ blob: [UInt8], _ budget: HuntBudget, at offset: Int = 0) -> [Member] {
        codecMembers(blob, budget, at: offset, what: "xz stream") { LZMADecompressor($0, start: $1) }
    }

    // MARK: - tar

    /// Regular-file members of an uncompressed tar. A header that stops the listing ends the
    /// walk and keeps the members read before it, the way the reference loop does.
    static func tarMembers(_ blob: [UInt8], _ budget: HuntBudget) -> [Member] {
        guard let tar = TarArchive(blob) else { return [] }
        var out: [Member] = []
        var count = 0
        for entry in tar.entries {
            if !entry.isFile { continue }
            count += 1
            if count > budget.maxMembers {
                budget.skip("tar members", "member cap \(budget.maxMembers)")
                break
            }
            let name = safeName(entry.name)
            guard let stream = try? tar.open(entry) else { continue }
            let read = readMember(stream, budget, "tar member \(name)")
            // A read that raises leaves the loop. Members already kept stay.
            if read.raised { return out }
            guard let raw = read.data else { continue }
            out.append(Member(name: name, data: raw))
        }
        return out
    }

    // MARK: - Entry point

    /// Members of an archive, in memory. Empty when the bytes are not that archive.
    public static func expand(
        _ blob: [UInt8], kind: String, budget: HuntBudget? = nil, wordlist: [[UInt8]]? = nil
    ) -> [Member] {
        let b = budget ?? HuntBudget.current
        switch kind {
        case "zip": return zipMembers(blob, b, wordlist)
        case "gzip": return gzipMembers(blob, b)
        case "bzip2": return bzip2Members(blob, b)
        case "xz": return xzMembers(blob, b)
        case "tar": return tarMembers(blob, b)
        default: return []
        }
    }

    /// `expand(blob[offset...], kind)` for a compressed stream, without copying the tail of a
    /// large file for every signature that turns out not to open.
    static func expandStream(_ blob: [UInt8], at offset: Int, kind: String, budget: HuntBudget) -> [Member] {
        switch kind {
        case "gzip": return gzipMembers(blob, budget, at: offset)
        case "bzip2": return bzip2Members(blob, budget, at: offset)
        case "xz": return xzMembers(blob, budget, at: offset)
        default: return expand(blob.slice(offset), kind: kind, budget: budget)
        }
    }

    /// True when the bytes open as a zip that lists at least one entry.
    static func zipHasEntries(_ blob: [UInt8]) -> Bool {
        guard let zip = ZipArchive(blob) else { return false }
        return !zip.entries.isEmpty
    }
}

/// Python `repr` of a `str`.
enum PyRepr {
    static func string(_ text: String) -> String {
        let scalars = text.unicodeScalars
        let quote: Unicode.Scalar = scalars.contains("'") && !scalars.contains("\"") ? "\"" : "'"
        var out = String.UnicodeScalarView()
        out.append(quote)
        func hex(_ v: UInt32, _ width: Int) -> String {
            let s = String(v, radix: 16)
            return String(repeating: "0", count: max(0, width - s.count)) + s
        }
        for u in scalars {
            switch u {
            case quote, "\\":
                out.append("\\")
                out.append(u)
            case "\t": out.append(contentsOf: "\\t".unicodeScalars)
            case "\n": out.append(contentsOf: "\\n".unicodeScalars)
            case "\r": out.append(contentsOf: "\\r".unicodeScalars)
            default:
                if u.value < 0x20 || u.value == 0x7F {
                    out.append(contentsOf: ("\\x" + hex(u.value, 2)).unicodeScalars)
                } else if u.value < 0x7F || PyChar.isPrintable(u) {
                    out.append(u)
                } else if u.value < 0x100 {
                    out.append(contentsOf: ("\\x" + hex(u.value, 2)).unicodeScalars)
                } else if u.value < 0x10000 {
                    out.append(contentsOf: ("\\u" + hex(u.value, 4)).unicodeScalars)
                } else {
                    out.append(contentsOf: ("\\U" + hex(u.value, 8)).unicodeScalars)
                }
            }
        }
        out.append(quote)
        return String(out)
    }
}
