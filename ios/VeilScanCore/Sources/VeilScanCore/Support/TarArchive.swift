/// Reader for uncompressed tar archives. Port of the reading half of CPython 3.12 `tarfile`.
///
/// `TarArchive(data)` is `tarfile.open(fileobj=io.BytesIO(data), mode="r:")`: nil where
/// that call raises `ReadError`. `entries` is `getmembers()`. `open` is `extractfile` and
/// returns a stream whose `read(n)` matches the `io.BufferedReader` tarfile hands back.
///
/// Names are decoded as UTF-8 with `surrogateescape`, the default on this platform. A Swift
/// `String` cannot hold the surrogate code points that handler produces, so each byte that
/// would become one is stored as U+FFFD instead. Valid UTF-8, including non-ASCII, is kept.
public struct TarArchive {
    public struct Entry {
        /// Python `TarInfo.name`, with undecodable bytes mapped to U+FFFD.
        public var name: String
        /// Python `TarInfo.size`. For a sparse member this is the expanded size.
        public var size: Int
        /// Python `TarInfo.isfile()`.
        public var isFile: Bool
        /// Python `TarInfo.type`, one byte.
        public var typeFlag: UInt8
        /// Python `TarInfo.offset_data`.
        public var dataOffset: Int

        var offset: Int
        var linkName: String
        var isLink: Bool
        var isSym: Bool
        /// Sparse map of (offset, length) data runs. Nil when the member is not sparse.
        var sparse: [(Int, Int)]?
    }

    public enum ReadError: Error, Equatable {
        /// The member data ends before `TarInfo.size` bytes. Python `ReadError`.
        case truncated
        /// A link whose target is missing, or a member that is not a file.
        case notAFile
    }

    /// `getmembers()` order. When a later header makes `getmembers()` raise, this holds the
    /// members read before that error and `listingFailed` is true.
    public private(set) var entries: [Entry] = []
    /// True when `getmembers()` would raise after the archive opened.
    public private(set) var listingFailed = false

    private let data: [UInt8]

    public init?(_ data: [UInt8]) {
        self.data = data
        var reader = TarReader(data)
        guard reader.openFirst() else { return nil }
        reader.loadRest()
        entries = reader.entries
        listingFailed = reader.listingFailed
    }

    /// Python `TarFile.extractfile(entry)`. Nil is not used: a member with no body throws
    /// `notAFile`, and a link is followed the way `extractfile` follows it.
    public func open(_ entry: Entry) throws -> MemberStream {
        let target = try resolved(entry)
        // extractfile also opens a member whose type it does not know, as a regular file.
        guard target.isFile || !TarHeader.supported(target.typeFlag) else { throw ReadError.notAFile }
        let reader = TarMemberReader(data: data, entry: target)
        return PyBufferedReader(raw: { try reader.read($0) })
    }

    /// The whole member, as `extractfile(entry).read()`. Empty when the member cannot be read.
    public func read(_ entry: Entry) -> [UInt8] {
        guard let stream = try? open(entry) else { return [] }
        var out: [UInt8] = []
        while true {
            guard let piece = try? stream.read(64 * 1024), !piece.isEmpty else { break }
            out.append(contentsOf: piece)
        }
        return out
    }

    private func resolved(_ entry: Entry, depth: Int = 0) throws -> Entry {
        if entry.isFile { return entry }
        if !(entry.isLink || entry.isSym) || depth > 100 { throw ReadError.notAFile }
        // Following a link calls getmembers(), which raises if the listing did not finish.
        if listingFailed { throw ReadError.truncated }
        // Hard links look backward; symbolic links look through the whole archive.
        let link: String
        if entry.isSym {
            let dir = TarArchive.dirname(entry.name)
            let joined = dir.isEmpty ? entry.linkName : dir + "/" + entry.linkName
            link = TarArchive.normpath(joined)
        } else {
            link = TarArchive.normpath(entry.linkName)
        }
        let limit: Int
        if entry.isSym {
            limit = entries.count
        } else {
            limit = entries.firstIndex { $0.offset == entry.offset && $0.name == entry.name } ?? entries.count
        }
        var i = limit - 1
        while i >= 0 {
            if TarArchive.normpath(entries[i].name) == link {
                return try resolved(entries[i], depth: depth + 1)
            }
            i -= 1
        }
        throw ReadError.notAFile
    }

    /// POSIX `os.path.normpath` for the slash-separated names tarfile stores.
    static func normpath(_ path: String) -> String {
        if path.isEmpty { return "." }
        let absolute = path.hasPrefix("/")
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if let last = parts.last, last != ".." {
                    parts.removeLast()
                } else if !absolute {
                    parts.append("..")
                }
            } else {
                parts.append(String(part))
            }
        }
        let joined = parts.joined(separator: "/")
        if absolute { return "/" + joined }
        return joined.isEmpty ? "." : joined
    }

    static func dirname(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        if slash == path.startIndex { return "/" }
        return String(path[..<slash])
    }
}

/// Raw member bytes, including sparse holes, matching `tarfile._FileInFile.read`.
private final class TarMemberReader {
    private let data: [UInt8]
    private let size: Int
    private let map: [(data: Bool, start: Int, stop: Int, offset: Int)]
    private var position = 0
    private var mapIndex = 0

    init(data: [UInt8], entry: TarArchive.Entry) {
        self.data = data
        self.size = Swift.max(0, entry.size)
        var built: [(Bool, Int, Int, Int)] = []
        if let sparse = entry.sparse {
            var last = 0
            var real = entry.dataOffset
            for (offset, length) in sparse {
                if offset > last { built.append((false, last, offset, 0)) }
                built.append((true, offset, offset + length, real))
                real += length
                last = offset + length
            }
            if last < self.size { built.append((false, last, self.size, 0)) }
        }
        if built.isEmpty { built.append((true, 0, self.size, entry.dataOffset)) }
        self.map = built
    }

    func read(_ n: Int) throws -> [UInt8] {
        if n <= 0 || position >= size || map.isEmpty { return [] }
        var want = Swift.min(n, size - position)
        var out: [UInt8] = []
        while want > 0 {
            while true {
                let slot = map[mapIndex]
                if slot.start <= position && position < slot.stop { break }
                mapIndex += 1
                if mapIndex == map.count { mapIndex = 0 }
            }
            let slot = map[mapIndex]
            let length = Swift.min(want, slot.stop - position)
            if slot.data {
                let from = slot.offset + (position - slot.start)
                if from < 0 || length > data.count - from { throw TarArchive.ReadError.truncated }
                out.append(contentsOf: data[from..<(from + length)])
            } else {
                out.append(contentsOf: repeatElement(UInt8(0), count: length))
            }
            position += length
            want -= length
        }
        return out
    }
}

/// Sequential reader matching `TarFile.next` and `TarInfo._fromtarfile`.
private struct TarReader {
    enum HeaderFault: Error {
        case empty, truncated, eof, invalid, subsequent
    }

    let data: [UInt8]
    var pos = 0
    var offset = 0
    var entries: [TarArchive.Entry] = []
    var listingFailed = false
    var pax: [String: String] = [:]
    var started = false

    init(_ data: [UInt8]) {
        self.data = data
    }

    /// `TarFile.__init__` reads the first member. False where that raises `ReadError`.
    mutating func openFirst() -> Bool {
        started = true
        do {
            _ = try nextMember(opening: true)
            return true
        } catch {
            return false
        }
    }

    mutating func loadRest() {
        while true {
            do {
                if try nextMember(opening: false) == nil { return }
            } catch {
                listingFailed = true
                return
            }
        }
    }

    private mutating func read(_ n: Int) -> [UInt8] {
        if n <= 0 || pos >= data.count { return [] }
        let end = Swift.min(data.count, pos + n)
        let out = Array(data[pos..<end])
        pos = end
        return out
    }

    /// One `TarFile.next()` call. Nil ends the listing. Throws where `next` raises.
    private mutating func nextMember(opening: Bool) throws -> TarArchive.Entry? {
        if !opening && offset != pos {
            if offset == 0 { return nil }
            let seek = offset - 1
            if seek < 0 || seek >= data.count { throw TarArchive.ReadError.truncated }
            pos = offset
        }
        while true {
            do {
                let entry = try fromTarfile(dircheck: true, follow: false)
                entries.append(entry)
                return entry
            } catch HeaderFault.eof {
                return nil
            } catch HeaderFault.invalid {
                if offset == 0 { throw HeaderFault.invalid }
                return nil
            } catch HeaderFault.empty {
                if offset == 0 { throw HeaderFault.empty }
                return nil
            } catch HeaderFault.truncated {
                if offset == 0 { throw HeaderFault.truncated }
                return nil
            } catch HeaderFault.subsequent {
                throw HeaderFault.subsequent
            }
        }
    }

    private mutating func fromTarfile(dircheck: Bool, follow: Bool) throws -> TarArchive.Entry {
        let buf = read(512)
        var info = try TarHeader.parse(buf, dircheck: dircheck)
        info.offset = pos - buf.count
        return try procMember(&info, follow: follow)
    }

    private mutating func procMember(_ info: inout TarHeader, follow: Bool) throws -> TarArchive.Entry {
        switch info.type {
        case 0x4C, 0x4B: // L, K
            return try procGNULong(&info)
        case 0x53: // S
            return try procSparse(&info)
        case 0x78, 0x67, 0x58: // x, g, X
            return try procPax(&info)
        default:
            return procBuiltin(&info)
        }
    }

    private mutating func procBuiltin(_ info: inout TarHeader) -> TarArchive.Entry {
        info.dataOffset = pos
        var next = info.dataOffset
        if info.isFile || !TarHeader.supported(info.type) {
            next += TarHeader.block(info.size)
        }
        offset = next
        info.apply(pax)
        if info.isDir { info.name = TarHeader.rstripSlashes(info.name) }
        return info.entry()
    }

    private mutating func procGNULong(_ info: inout TarHeader) throws -> TarArchive.Entry {
        let buf = read(TarHeader.block(info.size))
        var next: TarHeader
        do {
            let raw = read(512)
            next = try TarHeader.parse(raw, dircheck: false)
            next.offset = pos - raw.count
            next = try followMember(&next)
        } catch {
            throw HeaderFault.subsequent
        }
        next.offset = info.offset
        let text = TarHeader.nts(buf)
        if info.type == 0x4C {
            next.name = text
        } else {
            next.linkName = text
        }
        if next.isDir && next.name.hasSuffix("/") {
            next.name.removeLast()
        }
        return next.entry()
    }

    /// Finish a header that a GNU long name or pax header already consumed.
    private mutating func followMember(_ info: inout TarHeader) throws -> TarHeader {
        switch info.type {
        case 0x4C, 0x4B:
            let entry = try procGNULong(&info)
            return TarHeader.from(entry)
        case 0x53:
            let entry = try procSparse(&info)
            return TarHeader.from(entry)
        case 0x78, 0x67, 0x58:
            let entry = try procPax(&info)
            return TarHeader.from(entry)
        default:
            _ = procBuiltin(&info)
            return info
        }
    }

    private mutating func procSparse(_ info: inout TarHeader) throws -> TarArchive.Entry {
        var structs = info.sparseStructs
        var extended = info.sparseExtended
        let orig = info.sparseOrig
        while extended {
            let buf = read(512)
            var p = 0
            for _ in 0..<21 {
                guard p + 24 <= buf.count, let off = TarHeader.nti(Array(buf[p..<(p + 12)])),
                      let num = TarHeader.nti(Array(buf[(p + 12)..<(p + 24)]))
                else { break }
                if off != 0 && num != 0 { structs.append((off, num)) }
                p += 24
            }
            if buf.count <= 504 { throw HeaderFault.invalid }
            extended = buf[504] != 0
        }
        info.sparse = structs
        info.dataOffset = pos
        offset = info.dataOffset + TarHeader.block(info.size)
        info.size = orig
        return info.entry()
    }

    private mutating func procPax(_ info: inout TarHeader) throws -> TarArchive.Entry {
        let buf = read(TarHeader.block(info.size))
        var local = info.type == 0x67 ? pax : pax
        if info.type != 0x67 { local = pax }
        let parsed = try TarHeader.parsePax(buf, fallback: pax)
        if info.type == 0x67 {
            for (k, v) in parsed.fields { pax[k] = v }
            local = pax
        } else {
            for (k, v) in parsed.fields { local[k] = v }
        }

        var next: TarHeader
        do {
            let raw = read(512)
            next = try TarHeader.parse(raw, dircheck: false)
            next.offset = pos - raw.count
            next = try followMember(&next)
        } catch {
            throw HeaderFault.subsequent
        }

        if parsed.fields["GNU.sparse.map"] != nil {
            next.sparse = TarHeader.sparseMap(parsed.fields["GNU.sparse.map"] ?? "")
        } else if parsed.fields["GNU.sparse.size"] != nil {
            next.sparse = parsed.sparse00
        } else if parsed.fields["GNU.sparse.major"] == "1" && parsed.fields["GNU.sparse.minor"] == "0" {
            let sparse = try readSparse10()
            next.dataOffset = pos
            next.sparse = sparse
        }

        if info.type == 0x78 || info.type == 0x58 {
            next.apply(local)
            next.offset = info.offset
            if local["size"] != nil {
                var end = next.dataOffset
                if next.isFile || !TarHeader.supported(next.type) {
                    end += TarHeader.block(next.size)
                }
                offset = end
            }
        }
        return next.entry()
    }

    private mutating func readSparse10() throws -> [(Int, Int)] {
        var buf = read(512)
        guard let nl = buf.firstIndex(of: 0x0A) else { throw HeaderFault.invalid }
        let countText = String(decoding: buf[..<nl], as: UTF8.self)
        guard let fields = Int(countText) else { throw HeaderFault.invalid }
        buf = Array(buf[(nl + 1)...])
        var nums: [Int] = []
        var steps = 0
        while nums.count < fields * 2 {
            steps += 1
            if steps > data.count + 2 { throw HeaderFault.invalid }
            if !buf.contains(0x0A) {
                let more = read(512)
                if more.isEmpty { throw HeaderFault.invalid }
                buf.append(contentsOf: more)
                continue
            }
            guard let cut = buf.firstIndex(of: 0x0A) else { throw HeaderFault.invalid }
            let text = String(decoding: buf[..<cut], as: UTF8.self)
            guard let n = Int(text) else { throw HeaderFault.invalid }
            nums.append(n)
            buf = Array(buf[(cut + 1)...])
        }
        var pairs: [(Int, Int)] = []
        var i = 0
        while i + 1 < nums.count {
            pairs.append((nums[i], nums[i + 1]))
            i += 2
        }
        return pairs
    }
}

/// One parsed tar header, before and after the type-specific processing.
private struct TarHeader {
    var name = ""
    var linkName = ""
    var size = 0
    var type: UInt8 = 0x30
    var offset = 0
    var dataOffset = 0
    var sparse: [(Int, Int)]?
    var sparseStructs: [(Int, Int)] = []
    var sparseExtended = false
    var sparseOrig = 0

    var isDir: Bool { type == 0x35 }
    var isFile: Bool { type == 0x30 || type == 0 || type == 0x37 || type == 0x53 }
    var isLink: Bool { type == 0x31 }
    var isSym: Bool { type == 0x32 }

    func entry() -> TarArchive.Entry {
        TarArchive.Entry(
            name: name, size: size, isFile: isFile, typeFlag: type,
            dataOffset: dataOffset, offset: offset, linkName: linkName, isLink: isLink, isSym: isSym,
            sparse: sparse
        )
    }

    static func from(_ entry: TarArchive.Entry) -> TarHeader {
        var h = TarHeader()
        h.name = entry.name
        h.linkName = entry.linkName
        h.size = entry.size
        h.type = entry.typeFlag
        h.offset = entry.offset
        h.dataOffset = entry.dataOffset
        h.sparse = entry.sparse
        return h
    }

    static func supported(_ type: UInt8) -> Bool {
        switch type {
        case 0x30, 0, 0x31, 0x32, 0x35, 0x36, 0x37, 0x33, 0x34, 0x4C, 0x4B, 0x53:
            return true
        default:
            return false
        }
    }

    static func block(_ count: Int) -> Int {
        if count < 0 { return 0 }
        if count == 0 { return 0 }
        return (count + 511) / 512 * 512
    }

    static func rstripSlashes(_ name: String) -> String {
        var s = name
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    mutating func apply(_ headers: [String: String]) {
        for (keyword, value) in headers {
            if keyword == "GNU.sparse.name" {
                name = value
            } else if keyword == "GNU.sparse.size" || keyword == "GNU.sparse.realsize" {
                size = Int(value) ?? size
            } else if keyword == "path" {
                name = TarHeader.rstripSlashes(value)
            } else if keyword == "linkpath" {
                linkName = value
            } else if keyword == "size" {
                size = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            }
        }
    }

    static func parse(_ buf: [UInt8], dircheck: Bool) throws -> TarHeader {
        if buf.isEmpty { throw TarReader.HeaderFault.empty }
        if buf.count != 512 { throw TarReader.HeaderFault.truncated }
        if buf.allSatisfy({ $0 == 0 }) { throw TarReader.HeaderFault.eof }
        guard let chk = nti(Array(buf[148..<156])) else { throw TarReader.HeaderFault.invalid }
        let sums = checksums(buf)
        if chk != sums.0 && chk != sums.1 { throw TarReader.HeaderFault.invalid }

        var info = TarHeader()
        info.name = nts(Array(buf[0..<100]))
        guard let size = nti(Array(buf[124..<136])) else { throw TarReader.HeaderFault.invalid }
        info.size = size
        // Other numeric fields are parsed so a bad one rejects the header, as nti does.
        for span in [(100, 108), (108, 116), (116, 124), (136, 148), (329, 337), (337, 345)] {
            if nti(Array(buf[span.0..<span.1])) == nil { throw TarReader.HeaderFault.invalid }
        }
        info.type = buf[156]
        info.linkName = nts(Array(buf[157..<257]))
        let prefix = nts(Array(buf[345..<500]))
        if dircheck && info.type == 0 && info.name.hasSuffix("/") { info.type = 0x35 }
        if info.type == 0x53 {
            var pos = 386
            for _ in 0..<4 {
                guard let off = nti(Array(buf[pos..<(pos + 12)])),
                      let num = nti(Array(buf[(pos + 12)..<(pos + 24)]))
                else { break }
                info.sparseStructs.append((off, num))
                pos += 24
            }
            info.sparseExtended = buf[482] != 0
            info.sparseOrig = nti(Array(buf[483..<495])) ?? 0
        }
        if info.isDir { info.name = rstripSlashes(info.name) }
        let gnu = info.type == 0x4C || info.type == 0x4B || info.type == 0x53
        if !prefix.isEmpty && !gnu { info.name = prefix + "/" + info.name }
        return info
    }

    static func checksums(_ buf: [UInt8]) -> (Int, Int) {
        var unsigned = 256
        var signed = 256
        for i in 0..<512 where i < 148 || i >= 156 {
            unsigned += Int(buf[i])
            let v = Int(buf[i])
            signed += v >= 128 ? v - 256 : v
        }
        return (unsigned, signed)
    }

    /// Python `nti`. Nil where it raises `InvalidHeaderError`.
    static func nti(_ s: [UInt8]) -> Int? {
        if s.isEmpty { return nil }
        if s[0] == 0x80 || s[0] == 0xFF {
            var n = 0
            for i in 1..<s.count {
                if n > (Int.max >> 8) { return nil }
                n = (n << 8) + Int(s[i])
            }
            if s[0] == 0xFF {
                var span = 1
                for _ in 1..<s.count {
                    if span > Int.max / 256 { return nil }
                    span *= 256
                }
                n = -(span - n)
            }
            return n
        }
        let text = nts(s)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 0 }
        var n = 0
        for ch in trimmed.unicodeScalars {
            guard ch.value >= 48 && ch.value <= 55 else { return nil }
            if n > (Int.max - Int(ch.value - 48)) / 8 { return nil }
            n = n * 8 + Int(ch.value - 48)
        }
        return n
    }

    /// Python `nts` with the printable mapping of `surrogateescape`.
    static func nts(_ s: [UInt8]) -> String {
        var end = s.count
        if let z = s.firstIndex(of: 0) { end = z }
        return utf8Mapped(Array(s[..<end]))
    }

    static func utf8Mapped(_ bytes: [UInt8]) -> String {
        var scalars = String.UnicodeScalarView()
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b < 0x80 {
                scalars.append(Unicode.Scalar(b))
                i += 1
                continue
            }
            let need: Int
            if b & 0xE0 == 0xC0 { need = 2 }
            else if b & 0xF0 == 0xE0 { need = 3 }
            else if b & 0xF8 == 0xF0 { need = 4 }
            else {
                scalars.append("\u{FFFD}")
                i += 1
                continue
            }
            if i + need > bytes.count || !valid(bytes, i, need) {
                scalars.append("\u{FFFD}")
                i += 1
                continue
            }
            var value = Int(b & (need == 2 ? 0x1F : need == 3 ? 0x0F : 0x07))
            for k in 1..<need { value = (value << 6) | Int(bytes[i + k] & 0x3F) }
            scalars.append(Unicode.Scalar(value)!)
            i += need
        }
        return String(scalars)
    }

    static func valid(_ b: [UInt8], _ i: Int, _ need: Int) -> Bool {
        for k in 1..<need where b[i + k] & 0xC0 != 0x80 { return false }
        let lead = b[i]
        if need == 2 { return lead >= 0xC2 }
        if need == 3 {
            if lead == 0xE0 { return b[i + 1] >= 0xA0 }
            if lead == 0xED { return b[i + 1] < 0xA0 }
            return true
        }
        if lead == 0xF0 { return b[i + 1] >= 0x90 }
        if lead == 0xF4 { return b[i + 1] < 0x90 }
        return lead < 0xF4
    }

    struct PaxParse {
        var fields: [String: String] = [:]
        var sparse00: [(Int, Int)] = []
    }

    static func parsePax(_ buf: [UInt8], fallback: [String: String]) throws -> PaxParse {
        _ = fallback
        var pos = 0
        var encodingBinary = false
        var sawCharset = false
        var raw: [(String, [UInt8], [UInt8])] = []
        while pos < buf.count && buf[pos] != 0 {
            var j = pos
            var digits = 0
            while j < buf.count && buf[j] >= 0x30 && buf[j] <= 0x39 && digits < 20 {
                j += 1
                digits += 1
            }
            if digits == 0 || j >= buf.count || buf[j] != 0x20 { throw TarReader.HeaderFault.invalid }
            let lengthText = String(decoding: buf[pos..<j], as: UTF8.self)
            guard let length = Int(lengthText), length >= 5, pos + length <= buf.count else {
                throw TarReader.HeaderFault.invalid
            }
            let end = pos + length - 1
            if buf[end] != 0x0A { throw TarReader.HeaderFault.invalid }
            let body = Array(buf[(j + 1)..<end])
            guard let eq = body.firstIndex(of: 0x3D), eq > 0 else { throw TarReader.HeaderFault.invalid }
            let key = Array(body[..<eq])
            let value = Array(body[(eq + 1)...])
            raw.append((utf8Mapped(key), key, value))
            if key.elementsEqual(Array("hdrcharset".utf8)) && !sawCharset {
                sawCharset = true
                encodingBinary = value.elementsEqual(Array("BINARY".utf8))
            }
            pos += length
        }
        _ = encodingBinary
        var out = PaxParse()
        var offsets: [Int] = []
        var nums: [Int] = []
        for (keyword, keyBytes, valueBytes) in raw {
            let key = decodePax(keyBytes, utf8StrictFirst: true)
            let value: String
            if key == "path" || key == "linkpath" || key == "uname" || key == "gname" {
                value = decodePax(valueBytes, utf8StrictFirst: true)
            } else {
                value = decodePax(valueBytes, utf8StrictFirst: true)
            }
            out.fields[key] = value
            if keyBytes.elementsEqual(Array("GNU.sparse.offset".utf8)) {
                guard let n = Int(String(decoding: valueBytes, as: UTF8.self)) else {
                    throw TarReader.HeaderFault.invalid
                }
                offsets.append(n)
            } else if keyBytes.elementsEqual(Array("GNU.sparse.numbytes".utf8)) {
                guard let n = Int(String(decoding: valueBytes, as: UTF8.self)) else {
                    throw TarReader.HeaderFault.invalid
                }
                nums.append(n)
            }
            _ = keyword
        }
        out.sparse00 = Array(zip(offsets, nums))
        return out
    }

    /// Strict UTF-8, then the mapped `surrogateescape` fallback.
    static func decodePax(_ bytes: [UInt8], utf8StrictFirst: Bool) -> String {
        _ = utf8StrictFirst
        if let text = String(bytes: bytes, encoding: .utf8) { return text }
        return utf8Mapped(bytes)
    }

    static func sparseMap(_ text: String) -> [(Int, Int)] {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false).compactMap { Int($0) }
        var pairs: [(Int, Int)] = []
        var i = 0
        while i + 1 < parts.count {
            pairs.append((parts[i], parts[i + 1]))
            i += 2
        }
        return pairs
    }
}
