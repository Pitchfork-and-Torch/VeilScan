/// TIFF reader: classic and BigTIFF files, strips and tiles, uncompressed, PackBits,
/// LZW and Deflate data, horizontal predictor, and every page of a multi-page file.
///
/// Modes, sizes and samples follow Pillow's TIFF plugin. Pillow applies the Orientation tag while
/// it loads a TIFF, so an image comes back already transposed.
public enum TIFF {
    static let prefixes: [[UInt8]] = [
        [0x4D, 0x4D, 0x00, 0x2A], [0x49, 0x49, 0x2A, 0x00], [0x4D, 0x4D, 0x2A, 0x00],
        [0x49, 0x49, 0x00, 0x2A], [0x4D, 0x4D, 0x00, 0x2B], [0x49, 0x49, 0x2B, 0x00],
    ]

    public static func isTIFF(_ data: [UInt8]) -> Bool {
        prefixes.contains { data.starts(withBytes: $0) }
    }

    /// Size after `Image.open`: the Orientation tag already swaps the axes.
    public static func declaredSize(_ data: [UInt8]) -> (width: Int, height: Int)? {
        guard let reader = try? TIFFReader(data) else { return nil }
        return (reader.width, reader.height)
    }

    /// The first page as Pillow opens and loads it.
    public static func decode(_ data: [UInt8], maxPixels: Int? = nil) throws -> DecodedImage {
        let reader: TIFFReader
        do {
            reader = try TIFFReader(data)
        } catch let failure as OpenFailure {
            throw failure.error
        }
        try PillowLimits.bombCheck(width: reader.width, height: reader.height)
        try PillowLimits.pixelCap(width: reader.width, height: reader.height, maxPixels: maxPixels)
        do {
            return try reader.load()
        } catch let failure as OpenFailure {
            if case .notIdentified = failure { throw ImageDecodeError("unknown data organization") }
            throw failure.error
        }
    }
}

/// Port of Pillow's `TiffImageFile`: the directory chain, the per-page setup and the pixel load.
final class TIFFReader {
    struct Field {
        var type: Int
        var bytes: [UInt8]
    }

    private struct Page {
        var mode = ""
        var rawmode = ""
        var tileWidth = 0
        var tileHeight = 0
        var orientation = 1
        var compression = 1
        var usesCodec = false
        var bits: [Int] = []
        var fillOrder = 1
        var planar = 1
        var predictor = 1
        var tiled = false
        var offsets: [Int] = []
        var counts: [Int] = []
        var unitWidth = 0
        var unitHeight = 0
        var tiles: [(box: FrameCanvas.Box, offset: Int, stride: Int)] = []
        var palette: [UInt8]?
    }

    private let data: [UInt8]
    private let bigEndian: Bool
    /// Pillow treats a file as BigTIFF only when header byte 2 is 43.
    private let bigtiff: Bool
    private var nextIFD: Int?
    private var framePos: [Int] = []
    private var limits: [Int] = []
    private var remaining: Int
    private var frames: Int?
    private var frame = -1
    private var tags: [Int: Field] = [:]
    private var page = Page()
    private var held: DecodedImage?
    private var loaded: DecodedImage?

    private(set) var width = 0
    private(set) var height = 0
    var mode: String { page.mode }

    init(_ bytes: [UInt8]) throws {
        data = bytes
        guard TIFF.isTIFF(bytes), bytes.count >= 8 else { throw OpenFailure.notIdentified }
        bigEndian = bytes[0] == 0x4D
        bigtiff = bytes[2] == 43
        remaining = bytes.count
        if bigtiff {
            guard bytes.count >= 16 else { throw OpenFailure.notIdentified }
            nextIFD = TIFFReader.u64(bytes, 8, bigEndian: bigEndian)
        } else {
            nextIFD = bigEndian ? bytes.u32be(4) : bytes.u32le(4)
        }
        do {
            try seekInternal(0)
        } catch is Refused {
            throw OpenFailure.notIdentified
        }
    }

    /// A failure `Image.open` reports as an unidentified file and a later `seek` passes through.
    private struct Refused: Error {
        var text: String
    }

    private func u16(_ b: [UInt8], _ i: Int) -> Int { bigEndian ? b.u16be(i) : b.u16le(i) }
    private func u32(_ b: [UInt8], _ i: Int) -> Int { bigEndian ? b.u32be(i) : b.u32le(i) }
    private static func u64(_ b: [UInt8], _ i: Int, bigEndian: Bool) -> Int {
        if bigEndian { return b.u32be(i) << 32 | b.u32be(i + 4) }
        return b.u32le(i + 4) << 32 | b.u32le(i)
    }
    private func offsetValue(_ b: [UInt8], _ i: Int) -> Int {
        bigtiff ? TIFFReader.u64(b, i, bigEndian: bigEndian) : u32(b, i)
    }

    // MARK: Directories

    /// `ImageFileDirectory_v2.load`. `next` is nil when the directory could not be read to its end.
    private func loadDirectory(at offset: Int, limit: Int) -> (tags: [Int: Field], next: Int?, used: Int) {
        var out: [Int: Field] = [:]
        var used = 0
        var total = 0
        let cap = min(data.count, limit)
        let countSize = bigtiff ? 8 : 2
        let entrySize = bigtiff ? 20 : 12
        let inlineSize = bigtiff ? 8 : 4
        guard offset >= 0, offset + countSize <= data.count else { return (out, nil, used) }
        let count = bigtiff ? TIFFReader.u64(data, offset, bigEndian: bigEndian) : u16(data, offset)
        var pos = offset + countSize
        // A damaged count can be enormous; stop when the entries cannot fit in the file.
        let maxEntries = max(0, (data.count - pos) / entrySize + 1)
        for _ in 0..<min(count, maxEntries) {
            guard pos + entrySize <= data.count else { return (out, nil, used) }
            let tag = u16(data, pos)
            let type = u16(data, pos + 2)
            let n = bigtiff ? TIFFReader.u64(data, pos + 4, bigEndian: bigEndian) : u32(data, pos + 4)
            let inline = pos + (bigtiff ? 12 : 8)
            pos += entrySize
            if out[tag] != nil { continue }
            guard let unit = EXIFReader.unitSize[type] else { continue }
            let (size, overflow) = n.multipliedReportingOverflow(by: unit)
            if overflow { continue }
            var bytes: [UInt8]
            if size > inlineSize {
                let at = offsetValue(data, inline)
                total += size
                if total > cap { continue }
                used += size
                guard at >= 0, at + size <= data.count else { return (out, nil, used) }
                bytes = Array(data[at..<at + size])
            } else {
                bytes = Array(data[inline..<inline + size])
            }
            if bytes.isEmpty { continue }
            out[tag] = Field(type: type, bytes: bytes)
        }
        if count > maxEntries { return (out, nil, used) }
        let nextSize = bigtiff ? 8 : 4
        guard pos + nextSize <= data.count else { return (out, nil, used) }
        return (out, offsetValue(data, pos), used)
    }

    /// Fields libtiff reads from a directory, without Pillow's tag-data budget.
    private struct RawDirectory {
        var complete = false
        var fields: [Int: Field] = [:]
        var entries = 0
        var outOfLine = 0
    }

    /// Read a directory the way libtiff does: every entry that fits, values taken from the file.
    /// `unread` holds tags whose entry is present but whose value lies outside the file.
    private func rawDirectory(at offset: Int) -> (dir: RawDirectory, unread: Set<Int>, types: [Int: Int], counts: [Int: Int]) {
        var dir = RawDirectory()
        var unread = Set<Int>()
        var types: [Int: Int] = [:]
        var counts: [Int: Int] = [:]
        let countSize = bigtiff ? 8 : 2
        let entrySize = bigtiff ? 20 : 12
        let inlineSize = bigtiff ? 8 : 4
        guard offset >= 0, offset + countSize <= data.count else { return (dir, unread, types, counts) }
        let count = bigtiff ? TIFFReader.u64(data, offset, bigEndian: bigEndian) : u16(data, offset)
        guard count >= 0, offset + countSize + count * entrySize <= data.count else { return (dir, unread, types, counts) }
        dir.entries = count
        let widths: [Int: Int] = [
            1: 1, 2: 1, 6: 1, 7: 1, 3: 2, 8: 2, 4: 4, 9: 4, 11: 4, 13: 4, 5: 8, 10: 8, 12: 8, 16: 8, 17: 8, 18: 8,
        ]
        for i in 0..<count {
            let pos = offset + countSize + i * entrySize
            let tag = u16(data, pos)
            let type = u16(data, pos + 2)
            let n = bigtiff ? TIFFReader.u64(data, pos + 4, bigEndian: bigEndian) : u32(data, pos + 4)
            if types[tag] != nil { continue }
            types[tag] = type
            counts[tag] = n
            guard let unit = widths[type], n >= 0 else { continue }
            let (size, overflow) = n.multipliedReportingOverflow(by: unit)
            if overflow { unread.insert(tag); continue }
            let inline = pos + (bigtiff ? 12 : 8)
            let bytes: [UInt8]
            if size > inlineSize {
                let at = offsetValue(data, inline)
                dir.outOfLine += size
                guard at >= 0, size <= data.count, at + size <= data.count else {
                    unread.insert(tag)
                    continue
                }
                bytes = Array(data[at..<at + size])
            } else {
                guard size >= 0, inline + size <= data.count else { continue }
                bytes = Array(data[inline..<inline + size])
            }
            if bytes.isEmpty { continue }
            dir.fields[tag] = Field(type: type, bytes: bytes)
        }
        dir.complete = true
        return (dir, unread, types, counts)
    }

    /// Whether libtiff can read this directory. A failure on the first directory makes the open fail.
    /// A failure on a later directory leaves the canvas unchanged and is not an error.
    private func libtiffReads(at offset: Int) -> Bool {
        let loaded = rawDirectory(at: offset)
        let dir = loaded.dir
        guard dir.complete else { return false }
        func field(_ tag: Int) -> Field? { dir.fields[tag] }
        func values(_ tag: Int) -> [Int]? { field(tag).flatMap { ints($0) } }
        // These fields make TIFFReadDirectory fail when they are present and malformed.
        if loaded.types[258] != nil {
            guard loaded.types[258] == 3, !loaded.unread.contains(258),
                let values = values(258), !values.isEmpty, values[0] > 0
            else { return false }
        }
        if loaded.types[277] != nil {
            guard loaded.types[277] == 3, loaded.counts[277] == 1, !loaded.unread.contains(277) else { return false }
        }
        let tiled = loaded.types[324] != nil || loaded.types[322] != nil
        if tiled {
            guard loaded.types[324] != nil else { return false }
        } else {
            guard loaded.types[273] != nil else { return false }
        }
        if !tiled, loaded.types[278] != nil {
            guard loaded.types[278] == 3 || loaded.types[278] == 4, loaded.counts[278] == 1,
                !loaded.unread.contains(278), let rows = values(278)?.first, rows > 0
            else { return false }
        }
        if tiled {
            for tag in [322, 323] where loaded.types[tag] != nil {
                guard loaded.counts[tag] == 1, !loaded.unread.contains(tag),
                    let side = values(tag)?.first, side > 0
                else { return false }
            }
        }
        for tag in [279, 325] where loaded.types[tag] != nil {
            guard loaded.types[tag] == 3 || loaded.types[tag] == 4 || loaded.types[tag] == 16
            else { return false }
        }
        // ImageWidth and ImageLength are single integers. Any other count fails the directory.
        for tag in [256, 257] {
            guard loaded.types[tag] != nil, loaded.counts[tag] == 1, !loaded.unread.contains(tag),
                let side = values(tag)?.first, side > 0
            else { return false }
        }
        let strileTypes: Set<Int> = [1, 3, 4, 6, 8, 9, 13, 16, 17, 18]
        for tag in [273, 279, 324, 325] where loaded.types[tag] != nil {
            guard strileTypes.contains(loaded.types[tag]!) else { return false }
        }
        let photoTag = loaded.types[262]
        let photoOK = photoTag == 3 && loaded.counts[262] == 1 && !loaded.unread.contains(262)
        let photo = photoOK ? (values(262)?.first ?? 1) : 1
        if photo == 3 {
            // Without BitsPerSample, libtiff drops the colormap and then refuses the palette image.
            guard loaded.types[258] != nil, let depth = values(258)?.first, depth > 0, depth <= 16,
                let map = values(320), map.count == 3 << depth
            else { return false }
        }
        return true
    }

    /// Values libtiff reads for a strip or tile array. Only the first `limit` entries are fetched.
    /// Nil when the type is one libtiff rejects or those entries do not fit in the file.
    private func libtiffArray(_ tag: Int, limit: Int, at offset: Int) -> [Int]? {
        let countSize = bigtiff ? 8 : 2
        let entrySize = bigtiff ? 20 : 12
        let inlineSize = bigtiff ? 8 : 4
        guard offset >= 0, offset + countSize <= data.count else { return nil }
        let entries = bigtiff ? TIFFReader.u64(data, offset, bigEndian: bigEndian) : u16(data, offset)
        guard entries >= 0, offset + countSize + entries * entrySize <= data.count else { return nil }
        let widths: [Int: Int] = [1: 1, 3: 2, 4: 4, 6: 1, 8: 2, 9: 4, 13: 4, 16: 8, 17: 8, 18: 8]
        for i in 0..<entries {
            let pos = offset + countSize + i * entrySize
            guard u16(data, pos) == tag else { continue }
            let type = u16(data, pos + 2)
            let n = bigtiff ? TIFFReader.u64(data, pos + 4, bigEndian: bigEndian) : u32(data, pos + 4)
            guard let unit = widths[type], n >= 0, limit >= 0 else { return nil }
            let take = min(n, limit)
            if take == 0 { return [] }
            let (declared, overflow) = min(n, 10).multipliedReportingOverflow(by: unit)
            if overflow { return nil }
            let inline = pos + (bigtiff ? 12 : 8)
            let bytes: [UInt8]
            if declared <= inlineSize && take * unit <= inlineSize {
                guard inline + take * unit <= data.count else { return nil }
                bytes = Array(data[inline..<inline + take * unit])
            } else {
                let at = offsetValue(data, inline)
                let size = take * unit
                guard at >= 0, size <= data.count, at + size <= data.count else { return nil }
                bytes = Array(data[at..<at + size])
            }
            return ints(Field(type: type, bytes: bytes))
        }
        return nil
    }

    /// Integer values of a field. Nil when the field is absent or Pillow would not hold integers for it.
    private func ints(_ tag: Int) -> [Int]? {
        guard let f = tags[tag] else { return nil }
        return ints(f)
    }

    private func ints(_ f: Field) -> [Int]? {
        let b = f.bytes
        switch f.type {
        case 1: return b.map { Int($0) }
        case 3: return (0..<b.count / 2).map { u16(b, $0 * 2) }
        case 8: return (0..<b.count / 2).map { Int(Int16(truncatingIfNeeded: u16(b, $0 * 2))) }
        case 4, 13: return (0..<b.count / 4).map { u32(b, $0 * 4) }
        case 9: return (0..<b.count / 4).map { Int(Int32(truncatingIfNeeded: u32(b, $0 * 4))) }
        case 6: return b.map { Int(Int8(bitPattern: $0)) }
        case 16, 17, 18:
            return (0..<b.count / 8).map { i in
                let hi = u32(b, i * 8 + (bigEndian ? 0 : 4))
                let lo = u32(b, i * 8 + (bigEndian ? 4 : 0))
                return hi << 32 | lo
            }
        default: return nil
        }
    }

    private func int(_ tag: Int, _ fallback: Int) -> Int? {
        if tags[tag] == nil { return fallback }
        return ints(tag)?.first
    }

    // MARK: Frames

    func frameCount() throws -> Int {
        if frames == nil {
            let current = frame
            do {
                try seekInternal(framePos.count)
                while frames == nil { try seekInternal(frame + 1) }
                if frame != current { try seekInternal(current) }
            } catch let refused as Refused {
                throw OpenFailure.message(refused.text)
            }
        }
        return frames!
    }

    func seek(_ target: Int) throws {
        if target < 0 || (frames != nil && target >= frames!) {
            throw OpenFailure.message("attempt to seek outside sequence")
        }
        if target == frame { return }
        loaded = nil
        do {
            try seekInternal(target)
        } catch let refused as Refused {
            throw OpenFailure.message(refused.text)
        }
    }

    private func seekInternal(_ target: Int) throws {
        while framePos.count <= target {
            guard let next = nextIFD, next != 0 else { throw Refused(text: "no more images in TIFF file") }
            framePos.append(next)
            limits.append(remaining)
            let dir = loadDirectory(at: next, limit: remaining)
            remaining -= dir.used
            // A directory that cannot be read to its end keeps the link that led to it, which ends the chain.
            if let n = dir.next, !framePos.contains(n) {
                nextIFD = n
            } else {
                nextIFD = 0
            }
            if nextIFD == 0 && frames == nil { frames = target + 1 }
            frame += 1
        }
        tags = loadDirectory(at: framePos[target], limit: limits[target]).tags
        frame = target
        try setup()
    }

    private static let compressions: Set<Int> = [
        1, 2, 3, 4, 5, 6, 7, 8, 32771, 32773, 32809, 32946, 34676, 34677, 34925, 50000, 50001,
    ]

    /// `_setup`: the mode, the size and the tiles of the current page.
    private func setup() throws {
        if tags[0xBC01] != nil { throw OpenFailure.message("Windows Media Photo files not yet supported") }
        var p = Page()
        guard let compression = int(259, 1), TIFFReader.compressions.contains(compression) else {
            throw Refused(text: "\(ints(259)?.first ?? 0)")
        }
        p.compression = compression
        p.planar = int(284, 1) ?? 1
        // PhotometricInterpretation holds one value. Any other count is a KeyError, and get() uses 0.
        var photo = 0
        if tags[262] != nil {
            if let values = ints(262), values.count == 1 {
                photo = values[0]
            } else if ints(262) == nil {
                photo = -1
            }
        }
        if compression == 6 { photo = 6 }
        p.fillOrder = int(266, 1) ?? 0
        guard tags[256] != nil, tags[257] != nil else { throw Refused(text: "Missing dimensions") }
        guard let xsize = ints(256)?.first, let ysize = ints(257)?.first else {
            throw OpenFailure.message("Invalid dimensions")
        }
        p.tileWidth = xsize
        p.tileHeight = ysize
        p.orientation = int(274, 1) ?? 1
        if (5...8).contains(p.orientation) {
            width = ysize
            height = xsize
        } else {
            width = xsize
            height = ysize
        }

        var format = tags[339] == nil ? [1] : (ints(339) ?? [])
        if format.count > 1, format.max() == format.min() { format = [format[0]] }
        var bits = tags[258] == nil ? [1] : (ints(258) ?? [])
        var extra = tags[338] == nil ? [] : (ints(338) ?? [-1])
        var samples = int(277, compression == 6 && (photo == 2 || photo == 6) ? 3 : 1) ?? -1
        if p.planar == 2, !extra.isEmpty, extra.max() == 0 {
            bits = Array(bits.dropLast(min(bits.count, extra.count)))
            samples -= extra.count
            extra = []
        }
        if samples > 6 { throw Refused(text: "Invalid value for samples per pixel") }
        if samples < bits.count {
            bits = Array(bits.prefix(max(0, samples)))
        } else if samples > bits.count, bits.count == 1 {
            bits = [Int](repeating: bits[0], count: samples)
        }
        if bits.count != samples { throw Refused(text: "unknown data organization") }
        p.bits = bits

        guard var info = TIFFReader.openInfo(
            big: bigEndian, photo: photo, format: format, fill: p.fillOrder, bits: bits, extra: extra)
        else { throw Refused(text: "unknown pixel mode") }

        p.usesCodec = compression != 1
        if p.usesCodec {
            if p.fillOrder == 2 {
                // The strip codecs undo the fill order themselves.
                guard let plain = TIFFReader.openInfo(
                    big: bigEndian, photo: photo, format: format, fill: 1, bits: bits, extra: extra)
                else { throw Refused(text: "unknown pixel mode") }
                info = plain
            }
            if photo == 6 {
                info = ("RGB", compression == 7 && p.planar == 1 ? "RGB" : "RGBX")
            } else if info.1 == "I;16" {
                info.1 = "I;16N"
            } else if info.1.hasSuffix(";16B") || info.1.hasSuffix(";16L") {
                info.1 = String(info.1.dropLast()) + "N"
            }
            p.predictor = int(317, 1) ?? 1
            if tags[324] != nil {
                p.tiled = true
                p.offsets = ints(324) ?? []
                p.counts = ints(325) ?? []
                p.unitWidth = int(322, 0) ?? 0
                p.unitHeight = int(323, 0) ?? 0
            } else {
                p.offsets = ints(273) ?? []
                p.counts = ints(279) ?? []
                p.unitWidth = xsize
                p.unitHeight = int(278, ysize) ?? ysize
            }
        } else if tags[273] != nil || tags[324] != nil {
            var offsets: [Int]
            let w: Int
            let h: Int
            if tags[273] != nil {
                offsets = ints(273) ?? []
                h = int(278, ysize) ?? ysize
                w = xsize
            } else {
                offsets = ints(324) ?? []
                guard tags[322] != nil, tags[323] != nil, let tw = ints(322)?.first, let th = ints(323)?.first else {
                    throw OpenFailure.message("Invalid tile dimensions")
                }
                w = tw
                h = th
            }
            if w == xsize && h == ysize && p.planar != 2 { offsets = Array(offsets.suffix(1)) }
            var x = 0
            var y = 0
            for offset in offsets {
                let stride = x + w > xsize ? w * bits.reduce(0, +) / 8 : 0
                p.tiles.append(((x, y, min(x + w, xsize), min(y + h, ysize)), offset, stride))
                x += w
                if x >= xsize {
                    x = 0
                    y += h
                    if y >= ysize { y = 0 }
                }
            }
        } else {
            throw Refused(text: "unknown data organization")
        }
        p.mode = info.0
        p.rawmode = info.1

        if p.mode == "P" || p.mode == "PA" {
            guard let map = ints(320) else { throw Refused(text: "320") }
            let n = map.count / 3
            var palette = [UInt8](repeating: 0, count: n * 3)
            for i in 0..<n {
                palette[i * 3] = UInt8(truncatingIfNeeded: map[i] / 256)
                palette[i * 3 + 1] = UInt8(truncatingIfNeeded: map[n + i] / 256)
                palette[i * 3 + 2] = UInt8(truncatingIfNeeded: map[2 * n + i] / 256)
            }
            p.palette = palette
        }
        page = p
    }

    /// Pillow's `OPEN_INFO`: (mode, rawmode) for a sample layout, nil when Pillow has no entry.
    static func openInfo(
        big: Bool, photo: Int, format: [Int], fill: Int, bits: [Int], extra: [Int]
    ) -> (String, String)? {
        let order = big ? "B" : "L"
        let depth = bits.first ?? 0
        let uniform = bits.allSatisfy { $0 == depth }
        guard uniform, fill == 1 || fill == 2 else { return nil }
        let rev = fill == 2
        if format == [2] {
            guard photo == 1, !rev, extra.isEmpty, bits.count == 1 else { return nil }
            if depth == 8 { return ("L", "L") }
            if depth == 16 { return ("I", big ? "I;16BS" : "I;16S") }
            if depth == 32 { return ("I", big ? "I;32BS" : "I;32S") }
            return nil
        }
        if format == [3] {
            guard photo == 0 || photo == 1, !rev, extra.isEmpty, bits == [32] else { return nil }
            return ("F", big ? "F;32BF" : "F;32F")
        }
        guard format == [1] else { return nil }
        switch photo {
        case 0, 1:
            let inv = photo == 0
            if bits.count == 1, extra.isEmpty {
                let suffix = (inv ? "I" : "") + (rev ? "R" : "")
                switch depth {
                case 1: return ("1", suffix.isEmpty ? "1" : "1;" + suffix)
                case 2, 4: return ("L", "L;\(depth)" + suffix)
                case 8: return ("L", suffix.isEmpty ? "L" : "L;" + suffix)
                case 12: return !inv && !rev && !big ? ("I;16", "I;12") : nil
                case 16:
                    if rev { return !inv && !big ? ("I;16", "I;16R") : nil }
                    if big { return inv ? nil : ("I;16B", "I;16B") }
                    return ("I;16", "I;16")
                case 32: return !inv && !rev && !big ? ("I", "I;32N") : nil
                default: return nil
                }
            }
            if !inv, !rev, bits == [8, 8] {
                if extra == [0] { return ("L", "LX") }
                if extra == [1] { return ("La", "La") }
                if extra == [2] { return ("LA", "LA") }
            }
            return nil
        case 2:
            if depth == 8 {
                if bits.count == 3, extra.isEmpty { return ("RGB", rev ? "RGB;R" : "RGB") }
                guard !rev, (4...6).contains(bits.count) else { return nil }
                let pad = String(repeating: "X", count: bits.count - 4)
                if bits.count == 4, extra.isEmpty || extra == [999] { return ("RGBA", "RGBA") }
                guard extra.count == bits.count - 3, extra.dropFirst().allSatisfy({ $0 == 0 }) else { return nil }
                switch extra[0] {
                case 0: return ("RGB", "RGBX" + pad)
                case 1: return ("RGBA", "RGBa" + pad)
                case 2: return ("RGBA", "RGBA" + pad)
                default: return nil
                }
            }
            if depth == 16, !rev {
                if bits.count == 3, extra.isEmpty { return ("RGB", "RGB;16" + order) }
                guard bits.count == 4 else { return nil }
                if extra.isEmpty || extra == [2] { return ("RGBA", "RGBA;16" + order) }
                if extra == [0] { return ("RGB", "RGBX;16" + order) }
                if extra == [1] { return ("RGBA", "RGBa;16" + order) }
            }
            return nil
        case 3:
            if bits.count == 1, extra.isEmpty {
                switch depth {
                case 1, 2, 4: return ("P", "P;\(depth)" + (rev ? "R" : ""))
                case 8: return ("P", rev ? "P;R" : "P")
                default: return nil
                }
            }
            if !rev, bits == [8, 8] {
                if extra == [0] { return ("P", "PX") }
                if extra == [2] { return ("PA", "PA") }
            }
            return nil
        case 5:
            guard !rev else { return nil }
            if depth == 8, (4...6).contains(bits.count), extra == [Int](repeating: 0, count: bits.count - 4) {
                return ("CMYK", "CMYK" + String(repeating: "X", count: bits.count - 4))
            }
            if depth == 16, bits.count == 4, extra.isEmpty { return ("CMYK", "CMYK;16" + order) }
            return nil
        case 6:
            guard !rev, depth == 8, extra.isEmpty else { return nil }
            if bits.count == 1 { return ("L", "L") }
            if bits.count == 3 { return ("YCbCr", "YCbCr") }
            return nil
        case 8:
            return !rev && bits == [8, 8, 8] && extra.isEmpty ? ("LAB", "LAB") : nil
        default:
            return nil
        }
    }

    // MARK: Pixels

    /// The current page as Pillow holds it after `load()`.
    func load() throws -> DecodedImage {
        if let loaded { return loaded }
        let p = page
        try PillowLimits.bombCheck(width: p.tileWidth, height: p.tileHeight)
        // A coded page is read by libtiff. If libtiff cannot open the file, Pillow reports decoder
        // error -2 even when this reader would otherwise refuse the layout.
        if p.usesCodec {
            let broken = ImageDecodeError("decoder error -2")
            guard !framePos.isEmpty, libtiffReads(at: framePos[0]) else { throw broken }
        }
        guard let channels = RawUnpacker.channels(mode: p.mode) else {
            throw ImageDecodeError("TIFF mode \(p.mode) is not supported")
        }
        if p.planar == 2 && p.bits.count > 1, !(p.usesCodec && !libtiffReads(at: framePos[frame])) {
            throw ImageDecodeError(p.usesCodec ? "decoder error -2" : "TIFF files with separate sample planes are not supported")
        }
        let source = data
        let rawmode = p.rawmode
        // Pillow has no unpacker for these reversed layouts.
        if ["L;IR", "P;1R", "P;2R", "P;4R"].contains(rawmode) {
            throw ImageDecodeError("unknown raw mode for given image mode")
        }
        guard let unpacker = RawUnpacker.find(mode: p.mode, rawmode: rawmode) else {
            throw ImageDecodeError("unknown raw mode for given image mode")
        }
        // Pillow's raw decoder refuses a source row its buffer cannot hold. The error text is empty.
        if !p.usesCodec, unpacker.rowBytes(p.tileWidth) > 268_435_448 {
            throw ImageDecodeError("")
        }
        // Pillow keeps the canvas of the previous page when the next one has the same shape.
        var pixels: [UInt8]
        if let held, held.mode == p.mode, held.width == p.tileWidth, held.height == p.tileHeight {
            pixels = held.samples16 == nil ? held.pixels : TIFFReader.bytes16(held)
        } else {
            pixels = [UInt8](repeating: 0, count: p.tileWidth * p.tileHeight * channels)
        }
        let target = TileTarget(width: p.tileWidth, height: p.tileHeight, channels: channels)
        if p.usesCodec {
            try decodeCoded(p, unpacker: unpacker, into: &pixels, channels: channels)
        } else {
            var status = 0
            for tile in p.tiles {
                status = try decodeRawTile(
                    data: source, offset: tile.offset, unpacker: unpacker, stride: tile.stride, ystep: 1,
                    box: tile.box, into: &pixels, target: target)
                if status < 0 { break }
            }
            if status < 0 { throw CodecStatus.error(status) }
        }

        var image = DecodedImage(
            format: "TIFF", mode: p.mode, width: p.tileWidth, height: p.tileHeight, channels: channels,
            pixels: pixels, palette: p.palette, bitDepth: p.bits.first ?? 8)
        if p.mode == "I;16" || p.mode == "I;16B" {
            let high = p.mode == "I;16B" ? 0 : 1
            var samples = [UInt16](repeating: 0, count: p.tileWidth * p.tileHeight)
            for i in 0..<samples.count {
                samples[i] = UInt16(pixels[i * 2 + high]) << 8 | UInt16(pixels[i * 2 + 1 - high])
            }
            image.channels = 1
            image.pixels = []
            image.samples16 = samples
        }
        if (2...8).contains(p.orientation) { image = image.exifTransposed(p.orientation) }
        held = image
        loaded = image
        return image
    }

    private static func bytes16(_ image: DecodedImage) -> [UInt8] {
        let s = image.samples16 ?? []
        var out = [UInt8](repeating: 0, count: s.count * 2)
        let high = image.mode == "I;16B" ? 0 : 1
        for i in 0..<s.count {
            out[i * 2 + high] = UInt8(s[i] >> 8)
            out[i * 2 + 1 - high] = UInt8(s[i] & 0xFF)
        }
        return out
    }

    /// Strips or tiles through a codec, the way libtiff hands them to Pillow: whole units in native
    /// byte order with the predictor undone.
    private func decodeCoded(
        _ p: Page, unpacker: RawUnpacker, into pixels: inout [UInt8], channels: Int
    ) throws {
        let broken = ImageDecodeError("decoder error -2")
        // libtiff reads the first directory when it opens the file, and a failure there is an error
        // for every page. A later directory it cannot read leaves the canvas as it was, silently:
        // Pillow's decoder jumps to that directory and, when the jump fails, reports no error.
        guard !framePos.isEmpty, libtiffReads(at: framePos[0]) else { throw broken }
        if !libtiffReads(at: framePos[frame]) { return }
        guard [5, 8, 32946, 32773].contains(p.compression) else {
            // Pillow hands every compressed page to libtiff. A codec this reader does not hold
            // fails the same way a damaged strip does.
            throw broken
        }
        let xsize = p.tileWidth
        let ysize = p.tileHeight
        let pixelBits = p.bits.reduce(0, +)
        let depth = p.bits.first ?? 8
        guard xsize > 0, ysize > 0 else { throw broken }
        if p.predictor != 1 && !(p.predictor == 2 && (depth == 8 || depth == 16)) { throw broken }
        let sampleBytes = depth / 8
        let step = p.bits.count * max(1, sampleBytes)
        // Prefer the layout libtiff itself reads. Pillow may have skipped those tags.
        var page = p
        let loaded = rawDirectory(at: framePos[frame])
        let directory = loaded.dir
        func libInt(_ tag: Int, _ fallback: Int) -> Int {
            guard let field = directory.fields[tag], let value = ints(field)?.first else { return fallback }
            return value
        }
        // libtiff decides strips or tiles from the directory it reads, even when Pillow skipped those tags.
        if loaded.types[322] != nil || loaded.types[324] != nil {
            page.tiled = true
            page.unitWidth = libInt(322, 0)
            page.unitHeight = libInt(323, 0)
        } else if let rows = directory.fields[278].flatMap({ ints($0) })?.first, rows > 0 {
            page.tiled = false
            page.unitWidth = xsize
            page.unitHeight = rows
        } else {
            page.tiled = false
            page.unitWidth = xsize
            page.unitHeight = ysize
        }
        let uw = page.unitWidth
        guard uw > 0, page.unitHeight > 0 else { throw broken }
        let rowBytes = (uw * pixelBits + 7) / 8
        let across = page.tiled ? (xsize + uw - 1) / uw : 1
        let uh = page.tiled ? page.unitHeight : (page.unitHeight <= 0 ? ysize : min(page.unitHeight, ysize))
        guard uh > 0 else { throw broken }
        let down = (ysize + uh - 1) / uh
        let units = across * down
        // libtiff fetches only as many strip entries as there are strips. A count of 4 or less
        // takes one load path and a longer count takes another; mixing the two makes every read 0.
        let offsetTag = page.tiled ? 324 : 273
        let countTag = page.tiled ? 325 : 279
        if let offsetCount = loaded.counts[offsetTag], let byteCount = loaded.counts[countTag],
            (offsetCount <= 4) != (byteCount <= 4)
        {
            throw broken
        }
        if loaded.types[offsetTag] != nil {
            guard let offsets = libtiffArray(offsetTag, limit: units, at: framePos[frame]) else { throw broken }
            page.offsets = offsets
        }
        if loaded.types[countTag] != nil {
            guard let counts = libtiffArray(countTag, limit: units, at: framePos[frame]) else { throw broken }
            page.counts = counts
        }
        // Pillow's decoder compares the raw-mode row with the scanline libtiff reports.
        let libBits = libInt(258, 1) * max(1, libInt(277, 1))
        let libRow = (uw * libBits + 7) / 8
        guard unpacker.rowBytes(uw) == libRow, rowBytes == libRow else { throw broken }
        // libtiff sizes a single unit without a byte count from the file: everything the directory
        // and its out of line values do not take.
        var estimate: Int?
        if page.counts.isEmpty || (units == 1 && !page.offsets.isEmpty && page.offsets[0] != 0 && page.counts.first == 0) {
            let header = bigtiff ? 16 : 8
            let countSize = bigtiff ? 8 : 2
            let entrySize = bigtiff ? 20 : 12
            let nextSize = bigtiff ? 8 : 4
            let taken = header + countSize + directory.entries * entrySize + nextSize + directory.outOfLine
            estimate = data.count < taken ? data.count : data.count - taken
        }
        for unit in 0..<units {
            let x0 = unit % across * uw
            let y0 = unit / across * uh
            let rows = page.tiled ? uh : min(uh, ysize - y0)
            // Entries a short offset or count array does not cover read as zero.
            let offset = unit < page.offsets.count ? page.offsets[unit] : 0
            var count = unit < page.counts.count ? page.counts[unit] : 0
            if let estimate, unit == 0 { count = max(0, min(estimate, data.count - offset)) }
            guard offset >= 0, count > 0, offset + count <= data.count else { throw broken }
            var packed = Array(data[offset..<offset + count])
            if page.fillOrder == 2 { packed = packed.map { RawUnpacker.bitflip[Int($0)] } }
            let expected = rows * rowBytes
            var raw: [UInt8]
            switch page.compression {
            case 5:
                guard let out = TIFFReader.unLZW(packed, expected: expected) else { throw broken }
                raw = out
            case 32773:
                guard let out = TIFFReader.unPackBits(packed, expected: expected) else { throw broken }
                raw = out
            default:
                let result = Inflate.decode(packed, format: .zlib, limit: expected)
                guard !result.failed, result.output.count >= expected else { throw broken }
                raw = result.output
            }
            if depth == 16 && bigEndian {
                var i = 0
                while i + 1 < raw.count {
                    raw.swapAt(i, i + 1)
                    i += 2
                }
            }
            if p.predictor == 2 {
                for r in 0..<rows {
                    let base = r * rowBytes
                    if depth == 8 {
                        var i = step
                        while i < rowBytes {
                            raw[base + i] = raw[base + i] &+ raw[base + i - step]
                            i += 1
                        }
                    } else {
                        var i = step
                        while i + 1 < rowBytes {
                            let a = UInt16(raw[base + i]) | UInt16(raw[base + i + 1]) << 8
                            let b = UInt16(raw[base + i - step]) | UInt16(raw[base + i - step + 1]) << 8
                            let sum = a &+ b
                            raw[base + i] = UInt8(sum & 0xFF)
                            raw[base + i + 1] = UInt8(sum >> 8)
                            i += 2
                        }
                    }
                }
            }
            let copyWidth = min(uw, xsize - x0)
            let copyRows = min(rows, ysize - y0)
            raw.withUnsafeBufferPointer { src in
                pixels.withUnsafeMutableBufferPointer { dst in
                    for r in 0..<copyRows {
                        unpacker.unpack(
                            dst.baseAddress! + ((y0 + r) * xsize + x0) * channels, src.baseAddress! + r * rowBytes,
                            copyWidth)
                    }
                }
            }
        }
    }

    /// PackBits as libtiff decodes it. Nil when the data ends before `expected` bytes are out.
    static func unPackBits(_ input: [UInt8], expected: Int) -> [UInt8]? {
        var out = [UInt8]()
        out.reserveCapacity(expected)
        var i = 0
        while i < input.count && out.count < expected {
            let n = Int(Int8(bitPattern: input[i]))
            i += 1
            if n < 0 {
                if n == -128 { continue }
                guard i < input.count else { break }
                let run = min(1 - n, expected - out.count)
                out.append(contentsOf: [UInt8](repeating: input[i], count: run))
                i += 1
            } else {
                let run = min(n + 1, expected - out.count)
                guard i + run <= input.count else { break }
                out.append(contentsOf: input[i..<i + run])
                i += n + 1
            }
        }
        return out.count == expected ? out : nil
    }

    /// TIFF LZW: codes packed from the high bit, widths growing one code early.
    /// Nil when the stream is damaged or ends before `expected` bytes are out.
    static func unLZW(_ input: [UInt8], expected: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: expected)
        var prefix = [Int](repeating: -1, count: 4096)
        var suffix = [UInt8](repeating: 0, count: 4096)
        var length = [Int](repeating: 1, count: 4096)
        for i in 0..<256 { suffix[i] = UInt8(i) }
        var free = 258
        var width = 9
        var acc = 0
        var accBits = 0
        var pos = 0
        var produced = 0
        var old = -1
        var ok = true
        input.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                while produced < expected {
                    while accBits < width && pos < src.count {
                        acc = acc << 8 | Int(src[pos])
                        pos += 1
                        accBits += 8
                    }
                    if accBits < width {
                        ok = false
                        return
                    }
                    let code = (acc >> (accBits - width)) & ((1 << width) - 1)
                    accBits -= width
                    acc &= (1 << accBits) - 1
                    if code == 256 {
                        free = 258
                        width = 9
                        old = -1
                        continue
                    }
                    if code == 257 {
                        ok = false
                        return
                    }
                    var entry = code
                    if old < 0 {
                        if code > 255 {
                            ok = false
                            return
                        }
                    } else {
                        if code > free || (code == free && free >= 4096) {
                            ok = false
                            return
                        }
                        if free < 4096 {
                            // The new string is the previous one plus the first byte of this one.
                            var first = code == free ? old : code
                            while prefix[first] >= 0 { first = prefix[first] }
                            prefix[free] = old
                            suffix[free] = suffix[first]
                            length[free] = length[old] + 1
                            free += 1
                            if free > (1 << width) - 2 && width < 12 { width += 1 }
                        }
                        entry = code
                    }
                    let n = length[entry]
                    var at = produced + n - 1
                    var e = entry
                    while e >= 0 {
                        if at < expected { dst[at] = suffix[e] }
                        at -= 1
                        e = prefix[e]
                    }
                    produced += n
                    old = code
                }
            }
        }
        return ok ? out : nil
    }
}
