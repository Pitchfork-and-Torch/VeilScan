/// Reader for zip archives. Port of the reading half of CPython 3.12 `zipfile`.
///
/// `ZipArchive(data)` is `zipfile.ZipFile(io.BytesIO(data))`: nil where Python raises.
/// `entries` is `infolist()`. `open` is `ZipFile.open(info, pwd=...)` and returns a stream
/// whose `read(n)` gives the bytes, and fails at the call, where `ZipExtFile.read(n)` does.
public struct ZipArchive {
    public struct Entry {
        /// Python `ZipInfo.filename`: cut at the first NUL, and replaced by a matching
        /// Unicode path extra field.
        public var name: String
        /// Python `ZipInfo.is_dir()`.
        public var isDirectory: Bool
        /// Bit 0 of `flags`.
        public var isEncrypted: Bool
        public var method: Int
        public var compressedSize: Int
        public var uncompressedSize: Int
        public var crc32: UInt32
        /// Offset of the local header in the data, after the shift for prepended bytes.
        public var localHeaderOffset: Int
        public var flags: Int

        /// Python `ZipInfo.orig_filename`, which the local header has to repeat.
        var originalName: String
        var rawTime: Int
        /// Where the next member or the central directory starts.
        var endOffset: Int
    }

    public enum ReadError: Error, Equatable {
        /// An encrypted member and no password, or an empty one.
        case needsPassword
        case badPassword
        case badCRC
        case unsupportedMethod(Int)
        /// Compressed patched data (bit 5) or strong encryption (bit 6).
        case unsupportedFlags(Int)
        case corrupt
        case overLimit
    }

    /// `infolist()` order: central directory order, directories included.
    public private(set) var entries: [Entry] = []
    /// The archive comment.
    public private(set) var comment: [UInt8] = []

    private let data: [UInt8]

    private static let maxExtractVersion = 63

    public init?(_ data: [UInt8]) {
        self.data = data
        guard let end = ZipArchive.endRecord(data) else { return nil }
        comment = end.comment
        // Nonzero when other bytes come before the archive.
        let concat = end.location - end.size - end.offset
        let startDir = end.offset + concat
        if startDir < 0 { return nil }
        let dirEnd = Swift.min(data.count, startDir + end.size)

        func u16(_ i: Int) -> Int { Int(data[i]) | Int(data[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }

        var pos = Swift.min(startDir, data.count)
        var total = 0
        while total < end.size {
            if dirEnd - pos < 46 { return nil }
            if u32(pos) != 0x0201_4B50 { return nil }
            let nameLength = u16(pos + 28)
            let extraLength = u16(pos + 30)
            let commentLength = u16(pos + 32)
            let head = pos
            pos += 46
            // Short reads are not an error here; the next header fails instead.
            let rawName = Array(data[pos..<Swift.min(dirEnd, pos + nameLength)])
            pos += rawName.count
            let extra = Array(data[pos..<Swift.min(dirEnd, pos + extraLength)])
            pos += extra.count
            pos = Swift.min(dirEnd, pos + commentLength)

            let flags = u16(head + 8)
            let original: String
            if flags & 0x800 != 0 {
                guard let text = rawName.utf8String() else { return nil }
                original = text
            } else {
                original = ZipArchive.cp437(rawName)
            }
            if Int(data[head + 6]) > ZipArchive.maxExtractVersion { return nil }

            var entry = Entry(
                name: ZipArchive.sanitized(original),
                isDirectory: false,
                isEncrypted: flags & 1 != 0,
                method: u16(head + 10),
                compressedSize: u32(head + 20),
                uncompressedSize: u32(head + 24),
                crc32: UInt32(u32(head + 16)),
                localHeaderOffset: u32(head + 42),
                flags: flags,
                originalName: original,
                rawTime: u16(head + 12),
                endOffset: 0
            )
            if !ZipArchive.decodeExtra(extra, nameCRC: CRC32.checksum(rawName), into: &entry) { return nil }
            entry.localHeaderOffset += concat
            entry.isDirectory = entry.name.unicodeScalars.last == "/"
            entries.append(entry)
            total += 46 + nameLength + extraLength + commentLength
        }

        // Each member ends where the next header starts. Python sorts by header offset,
        // descending and stable, so of two entries that share a header only the first opens.
        var order = Array(entries.indices)
        order.sort { a, b in
            entries[a].localHeaderOffset != entries[b].localHeaderOffset
                ? entries[a].localHeaderOffset > entries[b].localHeaderOffset
                : a < b
        }
        var endOffset = startDir
        for i in order {
            entries[i].endOffset = endOffset
            endOffset = entries[i].localHeaderOffset
        }
    }

    private struct EndRecord {
        var size: Int
        var offset: Int
        var comment: [UInt8]
        var location: Int
    }

    /// `_EndRecData`, with `_EndRecData64` folded in. Nil where Python returns None or raises.
    private static func endRecord(_ data: [UInt8]) -> EndRecord? {
        func u16(_ i: Int) -> Int { Int(data[i]) | Int(data[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        func u64(_ i: Int) -> UInt64 { UInt64(u32(i)) | UInt64(u32(i + 4)) << 32 }
        let size = data.count
        let signature: [UInt8] = [0x50, 0x4B, 0x05, 0x06]

        var record: EndRecord
        if size >= 22 && data.hasBytes(signature, at: size - 22) && data[size - 2] == 0 && data[size - 1] == 0 {
            // No archive comment: the record is the last thing in the file.
            record = EndRecord(size: u32(size - 10), offset: u32(size - 6), comment: [], location: size - 22)
        } else {
            let searchStart = Swift.max(size - (1 << 16) - 22, 0)
            let start = data.rfind(signature, from: searchStart)
            if start < 0 || start + 22 > size { return nil }
            let commentEnd = Swift.min(size, start + 22 + u16(start + 20))
            record = EndRecord(
                size: u32(start + 12), offset: u32(start + 16), comment: Array(data[(start + 22)..<commentEnd]), location: start
            )
        }

        // Zip64 locator and record.
        var offset = record.location - 20
        if offset < 0 { return record }
        if u32(offset) != 0x0706_4B50 { return record }
        let diskNumber = u32(offset + 4)
        let recordOffset = u64(offset + 8)
        let disks = u32(offset + 16)
        if diskNumber != 0 || disks > 1 { return nil }
        offset -= 56
        if offset < 0 || recordOffset > UInt64(offset) { return nil }
        let rel = Int(recordOffset)
        var at = rel
        var extraSize = offset - rel
        if u32(at) != 0x0606_4B50 && rel != offset {
            // Prepended data shifts the record away from the offset the locator names.
            at = offset
            extraSize = 0
        }
        if u32(at) != 0x0606_4B50 { return nil }
        let recordSize = u64(at + 4)
        let dirSize = u64(at + 40)
        let dirOffset = u64(at + 48)
        let (sum, overflow) = dirOffset.addingReportingOverflow(dirSize)
        if overflow || sum != recordOffset { return nil }
        let (sized, overflow2) = recordSize.addingReportingOverflow(12)
        if overflow2 || sized != UInt64(56 + extraSize) { return nil }
        record.size = Int(dirSize)
        record.offset = Int(dirOffset)
        record.location = offset - extraSize
        return record
    }

    /// Sizes past this are kept as this value; no real archive holds them.
    private static let hugeSize: UInt64 = 1 << 62

    /// `ZipInfo._decodeExtra`. False where Python raises.
    private static func decodeExtra(_ extra: [UInt8], nameCRC: UInt32, into entry: inout Entry) -> Bool {
        func u64(_ field: ArraySlice<UInt8>) -> UInt64? {
            if field.count < 8 { return nil }
            var v: UInt64 = 0
            for (i, b) in field.prefix(8).enumerated() { v |= UInt64(b) << UInt64(8 * i) }
            return v
        }
        var fileSize = UInt64(entry.uncompressedSize)
        var compressedSize = UInt64(entry.compressedSize)
        var headerOffset = UInt64(entry.localHeaderOffset)
        var pos = 0
        while extra.count - pos >= 4 {
            let type = Int(extra[pos]) | Int(extra[pos + 1]) << 8
            let length = Int(extra[pos + 2]) | Int(extra[pos + 3]) << 8
            if length + 4 > extra.count - pos { return false }
            var field = extra[(pos + 4)..<(pos + 4 + length)]
            if type == 0x0001 {
                if fileSize == UInt64.max || fileSize == 0xFFFF_FFFF {
                    guard let v = u64(field) else { return false }
                    fileSize = v
                    field = field.dropFirst(8)
                }
                if compressedSize == 0xFFFF_FFFF {
                    guard let v = u64(field) else { return false }
                    compressedSize = v
                    field = field.dropFirst(8)
                }
                if headerOffset == 0xFFFF_FFFF {
                    guard let v = u64(field) else { return false }
                    headerOffset = v
                }
            } else if type == 0x7075 {
                if field.count < 5 { return false }
                let f = Array(field)
                let crc = UInt32(f[1]) | UInt32(f[2]) << 8 | UInt32(f[3]) << 16 | UInt32(f[4]) << 24
                if f[0] == 1 && crc == nameCRC {
                    guard let text = Array(f[5...]).utf8String() else { return false }
                    if !text.isEmpty { entry.name = sanitized(text) }
                }
            }
            pos += length + 4
        }
        entry.uncompressedSize = Int(Swift.min(fileSize, hugeSize))
        entry.compressedSize = Int(Swift.min(compressedSize, hugeSize))
        entry.localHeaderOffset = Int(Swift.min(headerOffset, hugeSize))
        return true
    }

    /// `_sanitize_filename`: the name ends at the first NUL.
    private static func sanitized(_ name: String) -> String {
        let scalars = name.unicodeScalars
        guard let cut = scalars.firstIndex(of: "\0") else { return name }
        return String(scalars[..<cut])
    }

    /// Python `bytes.decode("cp437")`.
    static func cp437(_ bytes: [UInt8]) -> String {
        var s = String.UnicodeScalarView()
        s.reserveCapacity(bytes.count)
        for b in bytes {
            s.append(b < 0x80 ? Unicode.Scalar(b) : Unicode.Scalar(cp437High[Int(b) - 0x80])!)
        }
        return String(s)
    }

    private static let cp437High: [UInt32] = [
        0x00C7, 0x00FC, 0x00E9, 0x00E2, 0x00E4, 0x00E0, 0x00E5, 0x00E7,
        0x00EA, 0x00EB, 0x00E8, 0x00EF, 0x00EE, 0x00EC, 0x00C4, 0x00C5,
        0x00C9, 0x00E6, 0x00C6, 0x00F4, 0x00F6, 0x00F2, 0x00FB, 0x00F9,
        0x00FF, 0x00D6, 0x00DC, 0x00A2, 0x00A3, 0x00A5, 0x20A7, 0x0192,
        0x00E1, 0x00ED, 0x00F3, 0x00FA, 0x00F1, 0x00D1, 0x00AA, 0x00BA,
        0x00BF, 0x2310, 0x00AC, 0x00BD, 0x00BC, 0x00A1, 0x00AB, 0x00BB,
        0x2591, 0x2592, 0x2593, 0x2502, 0x2524, 0x2561, 0x2562, 0x2556,
        0x2555, 0x2563, 0x2551, 0x2557, 0x255D, 0x255C, 0x255B, 0x2510,
        0x2514, 0x2534, 0x252C, 0x251C, 0x2500, 0x253C, 0x255E, 0x255F,
        0x255A, 0x2554, 0x2569, 0x2566, 0x2560, 0x2550, 0x256C, 0x2567,
        0x2568, 0x2564, 0x2565, 0x2559, 0x2558, 0x2552, 0x2553, 0x256B,
        0x256A, 0x2518, 0x250C, 0x2588, 0x2584, 0x258C, 0x2590, 0x2580,
        0x03B1, 0x00DF, 0x0393, 0x03C0, 0x03A3, 0x03C3, 0x00B5, 0x03C4,
        0x03A6, 0x0398, 0x03A9, 0x03B4, 0x221E, 0x03C6, 0x03B5, 0x2229,
        0x2261, 0x00B1, 0x2265, 0x2264, 0x2320, 0x2321, 0x00F7, 0x2248,
        0x00B0, 0x2219, 0x00B7, 0x221A, 0x207F, 0x00B2, 0x25A0, 0x00A0,
    ]

    /// Python `ZipFile.open(entry, pwd=password)`. The stream reads like `ZipExtFile`.
    public func open(_ entry: Entry, password: [UInt8]? = nil) throws -> MemberStream {
        // Python raises ValueError when it seeks to a negative offset.
        let header = entry.localHeaderOffset
        if header < 0 { throw ReadError.corrupt }
        if header > data.count - 30 { throw ReadError.corrupt }
        func u16(_ i: Int) -> Int { Int(data[i]) | Int(data[i + 1]) << 8 }
        if !data.hasBytes([0x50, 0x4B, 0x03, 0x04], at: header) { throw ReadError.corrupt }
        let nameLength = u16(header + 26)
        let extraLength = u16(header + 28)
        let nameStart = header + 30
        let rawName = Array(data[nameStart..<Swift.min(data.count, nameStart + nameLength)])
        let start = nameStart + rawName.count + extraLength

        if entry.flags & 0x20 != 0 { throw ReadError.unsupportedFlags(entry.flags) }
        if entry.flags & 0x40 != 0 { throw ReadError.unsupportedFlags(entry.flags) }

        let localName: String
        if u16(header + 6) & 0x800 != 0 {
            guard let text = rawName.utf8String() else { throw ReadError.corrupt }
            localName = text
        } else {
            localName = ZipArchive.cp437(rawName)
        }
        // Python compares code points; Swift string equality would also accept
        // canonically equivalent names.
        if !localName.unicodeScalars.elementsEqual(entry.originalName.unicodeScalars) { throw ReadError.corrupt }
        // Overlapped entries.
        if entry.compressedSize > entry.endOffset - start { throw ReadError.corrupt }

        var key: [UInt8]?
        if entry.isEncrypted {
            guard let password, !password.isEmpty else { throw ReadError.needsPassword }
            key = password
        }
        switch entry.method {
        case 0, 8, 12, 14:
            break
        default:
            throw ReadError.unsupportedMethod(entry.method)
        }
        return try ZipMemberStream(data: data, start: start, entry: entry, password: key)
    }

    /// The whole member. With a nil `limit` this is `ZipFile.open(entry, pwd).read()`.
    /// With a limit it is the capped 64 KiB read loop of `readCapped`, and fails with
    /// `overLimit` when the member holds more than `limit` bytes.
    public func read(_ entry: Entry, limit: Int? = nil, password: [UInt8]? = nil) -> Result<[UInt8], ReadError> {
        do {
            let stream = try open(entry, password: password)
            guard let limit else {
                guard let member = stream as? ZipMemberStream else { return .failure(.corrupt) }
                return .success(try member.readAll())
            }
            var out: [UInt8] = []
            let chunk = 64 * 1024
            while true {
                let want = limit >= Int.max - chunk ? chunk : Swift.min(chunk, limit + 1 - out.count)
                let piece = try stream.read(want)
                if piece.isEmpty { break }
                out.append(contentsOf: piece)
                if out.count > limit { return .failure(.overLimit) }
            }
            return .success(out)
        } catch let error as ReadError {
            return .failure(error)
        } catch {
            return .failure(.corrupt)
        }
    }
}

/// Port of `zipfile.ZipExtFile` for reading.
final class ZipMemberStream: MemberStream {
    /// `ZipExtFile.MAX_N`, which Python writes as `1 << 31 - 1`.
    private static let maxRead = 1 << 30
    private static let minRead = 4096

    private let source: [UInt8]
    /// How far the source has been handed to the decompressor: the file position.
    private var sourcePos: Int
    private let method: Int
    private var compressLeft: Int
    private var left: Int
    private let expectedCRC: UInt32
    private var runningCRC: UInt32 = 0
    private var eof = false
    private var readBuffer: [UInt8] = []
    private var offset = 0
    private var inflater: InflateStream?
    private var engine: StreamDecompressor?

    init(data: [UInt8], start: Int, entry: ZipArchive.Entry, password: [UInt8]?) throws {
        method = entry.method
        compressLeft = entry.compressedSize
        left = entry.uncompressedSize
        expectedCRC = entry.crc32
        if let password {
            var keys = ZipCryptoKeys(password)
            // Twelve header bytes; the last one checks the password.
            if start > data.count - 12 { throw ZipArchive.ReadError.corrupt }
            var check: UInt8 = 0
            for i in 0..<12 { check = keys.decrypt(data[start + i]) }
            compressLeft -= 12
            let want = entry.flags & 0x08 != 0 ? (entry.rawTime >> 8) & 0xFF : Int(entry.crc32 >> 24)
            if Int(check) != want { throw ZipArchive.ReadError.badPassword }
            let from = start + 12
            let to = Swift.min(data.count, from + Swift.max(0, compressLeft))
            var plain = [UInt8](repeating: 0, count: to - from)
            for i in 0..<plain.count { plain[i] = keys.decrypt(data[from + i]) }
            source = plain
            sourcePos = 0
        } else {
            source = data
            sourcePos = Swift.min(start, data.count)
        }
        switch method {
        case 8: inflater = InflateStream(source, start: sourcePos)
        case 12: engine = Bzip2Decompressor(source, start: sourcePos)
        case 14: engine = ZipLZMADecompressor(source, start: sourcePos)
        default: break
        }
    }

    /// `ZipExtFile.read(n)` for `n >= 0`.
    func read(_ n: Int) throws -> [UInt8] {
        let end = Swift.max(0, n) + offset
        if end < readBuffer.count {
            let out = Array(readBuffer[offset..<end])
            offset = end
            return out
        }
        var need = end - readBuffer.count
        var out = Array(readBuffer[offset...])
        readBuffer = []
        offset = 0
        while need > 0 && !eof {
            let piece = try read1(need)
            if need < piece.count {
                out.append(contentsOf: piece[..<need])
                readBuffer = piece
                offset = need
                break
            }
            out.append(contentsOf: piece)
            need -= piece.count
        }
        return out
    }

    /// `ZipExtFile.read()`: everything that is left.
    func readAll() throws -> [UInt8] {
        var out = Array(readBuffer[offset...])
        readBuffer = []
        offset = 0
        while !eof {
            out.append(contentsOf: try read1(ZipMemberStream.maxRead))
        }
        return out
    }

    /// `_read2`: hand up to `n` more compressed bytes to the decompressor.
    private func feed(_ n: Int) throws -> Int {
        if compressLeft <= 0 { return 0 }
        let want = Swift.min(Swift.max(n, ZipMemberStream.minRead), compressLeft)
        let got = Swift.max(0, Swift.min(want, source.count - sourcePos))
        compressLeft -= got
        if got == 0 { throw CodecError.truncated }
        sourcePos += got
        return got
    }

    private func read1(_ n: Int) throws -> [UInt8] {
        if eof || n <= 0 { return [] }
        var out: [UInt8]
        let bound = Swift.max(n, ZipMemberStream.minRead)
        if method == 0 {
            let got = try feed(n)
            out = Array(source[(sourcePos - got)..<sourcePos])
            eof = compressLeft <= 0
        } else if let inflater {
            let tail = sourcePos - inflater.position
            if n > tail { _ = try feed(n - tail) }
            out = try inflater.decompress(upTo: sourcePos, maxLength: bound)
            eof = inflater.eof || (compressLeft <= 0 && inflater.position == sourcePos)
            if eof { out.append(contentsOf: inflater.flush()) }
        } else if let engine {
            if engine.needsInput { _ = try feed(n) }
            out = try engine.decompress(upTo: sourcePos, maxLength: bound)
            eof = engine.eof || (compressLeft <= 0 && engine.needsInput)
        } else {
            throw ZipArchive.ReadError.unsupportedMethod(method)
        }
        if out.count > left { out.removeLast(out.count - left) }
        left -= out.count
        if left <= 0 { eof = true }
        runningCRC = CRC32.checksum(out, seed: runningCRC)
        if eof && runningCRC != expectedCRC { throw ZipArchive.ReadError.badCRC }
        return out
    }
}

/// Traditional PKWARE stream cipher (`zipfile._ZipDecrypter`).
private struct ZipCryptoKeys {
    private var key0: UInt32 = 305_419_896
    private var key1: UInt32 = 591_751_049
    private var key2: UInt32 = 878_082_192

    private static let table: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0xEDB8_8320 : c >> 1 }
        return c
    }

    init(_ password: [UInt8]) {
        for b in password { update(b) }
    }

    private mutating func update(_ c: UInt8) {
        key0 = (key0 >> 8) ^ ZipCryptoKeys.table[Int((key0 ^ UInt32(c)) & 0xFF)]
        key1 = (key1 &+ (key0 & 0xFF)) &* 134_775_813 &+ 1
        key2 = (key2 >> 8) ^ ZipCryptoKeys.table[Int((key2 ^ (key1 >> 24)) & 0xFF)]
    }

    mutating func decrypt(_ c: UInt8) -> UInt8 {
        let k = key2 | 2
        let plain = c ^ UInt8(truncatingIfNeeded: (k &* (k ^ 1)) >> 8)
        update(plain)
        return plain
    }
}
