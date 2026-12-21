// Flag-bearing reads of a packed sample bit stream: the part of `veilscan.hunt.payloads`
// the audio walks consume. Hits without a flag are not reported by the audio pass, so they
// are not built here, but every inflate probe still runs in the reference order so the
// work budget is charged the same way.

struct AudioPayloadHit {
    var kind: String
    var flags: [String]
    var text: String
    var confidence: Double
}

enum AudioPayload {
    /// Only this much of a packed bit stream is inspected.
    static let sampleBytes = 256 * 1024

    private static let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let jpegMagic: [UInt8] = [0xFF, 0xD8, 0xFF]
    private static let zipLocal: [UInt8] = [0x50, 0x4B, 0x03, 0x04]
    private static let pdfMagic: [UInt8] = [0x25, 0x50, 0x44, 0x46]
    private static let gzipMagic: [UInt8] = [0x1F, 0x8B, 0x08]
    private static let sevenZip: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]
    private static let gif89: [UInt8] = Array("GIF89a".utf8)
    private static let gif87: [UInt8] = Array("GIF87a".utf8)

    private static let magics: [(bytes: [UInt8], name: String)] = [
        (pngMagic, "png"), (jpegMagic, "jpeg"), (zipLocal, "zip"), (pdfMagic, "pdf"), (gzipMagic, "gzip"),
        (sevenZip, "7z"), (gif89, "gif"), (gif87, "gif"),
    ]

    private static let streamHeaders: [[UInt8]] = [[0x78, 0x01], [0x78, 0x9C], [0x78, 0xDA], gzipMagic]

    /// `extract_strings`: unique printable ASCII runs of at least `minLen` bytes, in order.
    static func extractStrings(_ data: [UInt8], minLen: Int = 8, limit: Int = 400) -> [String] {
        let piece = 4097
        let least = max(1, minLen)
        var out: [String] = []
        var seen = Set<String>()
        let n = data.count
        var i = 0
        while i < n {
            if data[i] < 0x20 || data[i] > 0x7E {
                i += 1
                continue
            }
            let start = i
            while i < n && data[i] >= 0x20 && data[i] <= 0x7E { i += 1 }
            let end = i
            if end - start < least { continue }
            var pos = start
            while pos < end {
                let stop = min(end, pos + piece)
                if stop - pos >= minLen {
                    let text = String(decoding: data[pos..<stop], as: UTF8.self)
                    if seen.insert(text).inserted { out.append(text) }
                }
                pos += piece
            }
            if end < n && out.count >= limit { return out }
        }
        return out.count > limit ? Array(out[..<limit]) : out
    }

    /// `_try_inflate`: zlib, raw, then gzip. The first non-empty output wins.
    private static func tryInflate(_ data: [UInt8], from: Int, maxLength: Int) -> [UInt8]? {
        let end = min(data.count, from + maxLength)
        if end - from < 8 { return nil }
        let blob = Array(data[from..<end])
        for format in [Inflate.Format.zlib, .raw, .gzip] {
            if let out = boundedInflate(blob, format: format, what: "bitstream zlib probe"), !out.isEmpty {
                return out
            }
        }
        return nil
    }

    /// `inspect_payload`, flag-bearing hits only. `visit` returns false to stop the walk.
    static func inspect(_ raw: [UInt8], flags cre: FlagPattern, _ visit: (AudioPayloadHit) -> Bool) {
        if raw.isEmpty { return }
        let sample = raw.count > sampleBytes ? Array(raw[..<sampleBytes]) : raw

        if cre.mayHoldFlag(sample) {
            let flags = cre.findFlags(bytes: sample)
            if !flags.isEmpty {
                // 4096 characters never span more than 16384 bytes.
                let head = sample.count > 16400 ? Array(sample[..<16400]) : sample
                let text = head.utf8Lossy().pyPrefix(4096)
                if !visit(AudioPayloadHit(kind: "flags", flags: flags, text: text, confidence: 0.96)) { return }
            }
            for s in extractStrings(sample, minLen: 8, limit: 80) {
                let hits = cre.findFlags(s)
                if !hits.isEmpty {
                    let hit = AudioPayloadHit(kind: "strings", flags: hits, text: s.pyPrefix(4096), confidence: 0.93)
                    if !visit(hit) { return }
                }
            }
        }

        for (magic, name) in magics {
            let idx = sample.find(magic)
            if idx < 0 { continue }
            let headFlags = { cre.findFlags(bytes: Array(sample[idx..<min(sample.count, idx + 4096)])) }
            var flags: [String]
            switch name {
            case "zip":
                flags = headFlags()
                if flags.isEmpty || !ZipDirectoryCheck.hasMembers(Array(sample[idx...])) { continue }
            case "gzip":
                if tryInflate(sample, from: idx, maxLength: 256 * 1024) == nil { continue }
                flags = headFlags()
            case "png":
                if sample.count - idx < 16 || !sample.hasBytes([0x49, 0x48, 0x44, 0x52], at: idx + 12) { continue }
                flags = headFlags()
            default:
                if idx != 0 { continue }
                flags = headFlags()
            }
            if flags.isEmpty { continue }
            let hit = AudioPayloadHit(
                kind: "magic", flags: flags, text: "\(name) signature at bitstream offset \(idx)", confidence: 0.9)
            if !visit(hit) { return }
        }

        for header in streamHeaders {
            var start = 0
            var found = 0
            while found < 3 {
                let idx = sample.find(header, from: start)
                if idx < 0 { break }
                start = idx + 1
                if idx > 64 && header.count == 3 { continue }
                guard let inflated = tryInflate(sample, from: idx, maxLength: 512 * 1024) else { continue }
                found += 1
                let hits = cre.findFlags(bytes: inflated)
                if hits.isEmpty { continue }
                let head = inflated.count > 512 ? Array(inflated[..<512]) : inflated
                let preview = head.utf8String() ?? head.latin1String()
                if !visit(AudioPayloadHit(kind: "zlib", flags: hits, text: preview, confidence: 0.94)) { return }
            }
        }
    }
}

/// Whether Python's `zipfile.ZipFile` opens the bytes and lists at least one member.
enum ZipDirectoryCheck {
    private static let endSize = 22
    private static let locatorSize = 20
    private static let end64Size = 56
    private static let centralSize = 46

    @inline(__always)
    private static func u64(_ d: [UInt8], _ i: Int) -> UInt64 {
        UInt64(d.u32le(i)) | (UInt64(d.u32le(i + 4)) << 32)
    }

    static func hasMembers(_ d: [UInt8]) -> Bool {
        let n = d.count
        let signature: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
        var location = -1
        if n >= endSize && d.hasBytes(signature, at: n - endSize) && d[n - 2] == 0 && d[n - 1] == 0 {
            location = n - endSize
        } else {
            let from = max(n - (1 << 16) - endSize, 0)
            let start = d.rfind(signature, from: from)
            if start < 0 || start + endSize > n { return false }
            location = start
        }
        var dirSize = UInt64(d.u32le(location + 12))
        var recordAt = UInt64(location)

        // ZIP64 locator and end record.
        var offset = location - locatorSize
        if offset >= 0 && d.hasBytes([0x50, 0x4B, 0x06, 0x07], at: offset) {
            let diskno = d.u32le(offset + 4)
            let reloff = u64(d, offset + 8)
            let disks = d.u32le(offset + 16)
            if diskno != 0 || disks > 1 { return false }
            offset -= end64Size
            if offset < 0 || reloff > UInt64(offset) { return false }
            var at = Int(reloff)
            var extra = offset - at
            let magic64: [UInt8] = [0x50, 0x4B, 0x06, 0x06]
            if at + end64Size > n { return false }
            if !d.hasBytes(magic64, at: at) && at != offset {
                at = offset
                extra = 0
                if at + end64Size > n { return false }
            }
            if !d.hasBytes(magic64, at: at) { return false }
            let sz = u64(d, at + 4)
            let size64 = u64(d, at + 40)
            let offset64 = u64(d, at + 48)
            let (sum, overflow) = offset64.addingReportingOverflow(size64)
            if overflow || sum != reloff { return false }
            let (szTotal, szOverflow) = sz.addingReportingOverflow(12)
            if szOverflow || szTotal != UInt64(end64Size + extra) { return false }
            dirSize = size64
            recordAt = UInt64(offset - extra)
        }

        if dirSize > recordAt { return false }
        let startDir = Int(recordAt - dirSize)
        let dirEnd = dirSize > UInt64(n - startDir) ? n : startDir + Int(dirSize)
        var pos = startDir
        var total: UInt64 = 0
        var members = 0
        while total < dirSize {
            if pos + centralSize > dirEnd { return false }
            if !d.hasBytes([0x50, 0x4B, 0x01, 0x02], at: pos) { return false }
            let extractVersion = d[pos + 6]
            let flagBits = d.u16le(pos + 8)
            var compressSize = UInt64(d.u32le(pos + 20))
            var fileSize = UInt64(d.u32le(pos + 24))
            let nameLen = d.u16le(pos + 28)
            let extraLen = d.u16le(pos + 30)
            let commentLen = d.u16le(pos + 32)
            var headerOffset = UInt64(d.u32le(pos + 42))
            pos += centralSize
            let name = Array(d[min(pos, dirEnd)..<min(pos + nameLen, dirEnd)])
            pos = min(pos + nameLen, dirEnd)
            if flagBits & 0x800 != 0 && name.utf8String() == nil { return false }
            var extraField = Array(d[pos..<min(pos + extraLen, dirEnd)])
            pos = min(pos + extraLen, dirEnd)
            pos = min(pos + commentLen, dirEnd)
            if extractVersion > 63 { return false }
            let nameCRC = CRC32.checksum(name)
            while extraField.count >= 4 {
                let tp = extraField.u16le(0)
                let ln = extraField.u16le(2)
                if ln + 4 > extraField.count { return false }
                var data = Array(extraField[4..<(ln + 4)])
                if tp == 0x0001 {
                    if fileSize == 0xFFFF_FFFF_FFFF_FFFF || fileSize == 0xFFFF_FFFF {
                        if data.count < 8 { return false }
                        fileSize = u64(data, 0)
                        data.removeFirst(8)
                    }
                    if compressSize == 0xFFFF_FFFF {
                        if data.count < 8 { return false }
                        compressSize = u64(data, 0)
                        data.removeFirst(8)
                    }
                    if headerOffset == 0xFFFF_FFFF {
                        if data.count < 8 { return false }
                        headerOffset = u64(data, 0)
                    }
                } else if tp == 0x7075 {
                    if data.count < 5 { return false }
                    if data[0] == 1 && UInt32(truncatingIfNeeded: data.u32le(1)) == nameCRC {
                        if Array(data[5...]).utf8String() == nil { return false }
                    }
                }
                extraField.removeFirst(ln + 4)
            }
            members += 1
            total += UInt64(centralSize + nameLen + extraLen + commentLen)
        }
        return members > 0
    }
}
