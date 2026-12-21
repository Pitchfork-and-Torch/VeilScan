/// How a PNG stream operation ended, sorted the way Pillow sorts its exceptions.
enum PNGFailure: Error {
    /// `EOFError`: a data chunk or the end of the image.
    case eof(String)
    /// `SyntaxError`: the file is not a usable PNG.
    case syntax(String)
    /// `struct.error` or `IndexError`: a read came back short.
    case short
    /// `OSError` or `ValueError`, passed through with this text.
    case message(String)

    var error: ImageDecodeError {
        switch self {
        case .eof(let text), .syntax(let text), .message(let text): return ImageDecodeError(text)
        case .short: return ImageDecodeError("image file is truncated")
        }
    }
}

/// PNG and APNG reader that follows Pillow's `PngImageFile` step by step: the chunk walk at open,
/// `seek` with frame disposal, and `load` with blending, so every frame holds what Pillow holds.
final class PNGReader {
    typealias Box = FrameCanvas.Box
    private typealias ChunkHead = (cid: [UInt8], pos: Int, length: Int)

    enum Transparency {
        case index(Int)
        case alphas([UInt8])
        case gray(Int)
        case rgb(Int, Int, Int)
    }

    private struct Info {
        var transparency: Transparency?
        var interlace = false
        var bbox: Box?
        var disposal: Int?
        var blend: Int?
        var defaultImage = false
    }

    private struct Tile {
        var box: Box
        var offset: Int
    }

    private let data: [UInt8]
    private var pos = 8
    private var queue: [ChunkHead] = []

    // Stream state (`PngStream`).
    private var info = Info()
    private var imMode = ""
    private var rawmode = ""
    private var imSize = (0, 0)
    private var depth = 8
    private var paletteBytes: [UInt8]?
    private var imFrames: Int?
    private var seqNum: Int?
    private var imTile: Tile?
    private var saved: (info: Info, tile: Tile?, seq: Int?) = (Info(), nil, nil)

    // Image state (`PngImageFile`).
    private(set) var mode = ""
    private(set) var width = 0
    private(set) var height = 0
    private(set) var frames = 1
    private var animated = false
    private var tile: Tile?
    private var prepareIdat = 0
    private var rewindIdat = 0
    private var rewindPos = 0
    private var idat = 0
    private var frame = 0
    private var im: FrameCanvas?
    private var prevIm: FrameCanvas?
    private var disposeOp: Int?
    private var blendOp: Int?
    private var disposeExtent: Box?
    private var interlacedLoads = 0

    init(_ bytes: [UInt8]) throws {
        data = bytes
        guard PNG.isPNG(bytes) else { throw PNGFailure.syntax("not a PNG file") }
        var last: ChunkHead = ([], 0, 0)
        while true {
            last = try readChunk()
            do {
                if try call(last) {
                    try checkCRC(last)
                } else {
                    _ = try safeRead(last.length)
                    try checkCRC(last)
                }
            } catch PNGFailure.eof {
                break
            }
        }
        mode = imMode
        width = imSize.0
        height = imSize.1
        tile = imTile
        frames = imFrames ?? 1
        prepareIdat = last.cid == PNGReader.fdAT ? last.length - 4 : last.length
        if imFrames != nil {
            saved = (info, imTile, seqNum)
            rewindIdat = prepareIdat
            rewindPos = pos
            if info.defaultImage { frames += 1 }
            try seekInternal(0, rewind: false)
        }
        animated = frames > 1
        if mode.isEmpty || width <= 0 || height <= 0 { throw PNGFailure.syntax("not identified by this driver") }
    }

    // MARK: Chunk stream

    private static let fdAT = Array("fdAT".utf8)
    private static let fcTL = Array("fcTL".utf8)
    private static let iend = Array("IEND".utf8)
    private static let idatName = Array("IDAT".utf8)

    private func skip(_ n: Int) {
        pos = min(data.count, pos + n)
    }

    private func readChunk() throws -> ChunkHead {
        if let head = queue.popLast() {
            pos = head.pos
            return head
        }
        let start = pos
        skip(8)
        let got = pos - start
        guard got >= 4 else { throw PNGFailure.short }
        let cid = Array(data[start + 4..<pos])
        let isWord = cid.count == 4
            && cid.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 95 }
        guard isWord else { throw PNGFailure.syntax("broken PNG file (chunk \(EXIFReader.bytesRepr(cid)))") }
        return (cid, pos, data.u32be(start))
    }

    /// `ImageFile._safe_read`: the offset of `length` bytes, all of which must be present.
    private func safeRead(_ length: Int) throws -> Int {
        let start = pos
        if length <= 0 { return start }
        if pos + length > data.count {
            pos = data.count
            throw PNGFailure.message("Truncated File Read")
        }
        pos += length
        return start
    }

    private func checkCRC(_ head: ChunkHead) throws {
        let name = EXIFReader.bytesRepr(head.cid)
        guard pos + 4 <= data.count else {
            pos = data.count
            throw PNGFailure.syntax("broken PNG file (incomplete checksum in \(name))")
        }
        let stored = UInt32(data.u32be(pos))
        pos += 4
        if CRC32.checksum(data[head.pos - 4..<head.pos + head.length]) != stored {
            throw PNGFailure.syntax("broken PNG file (bad header checksum in \(name))")
        }
    }

    private static let modes: [Int: (String, String)] = [
        0x0100: ("1", "1"), 0x0200: ("L", "L;2"), 0x0400: ("L", "L;4"), 0x0800: ("L", "L"),
        0x1000: ("I;16", "I;16B"), 0x0802: ("RGB", "RGB"), 0x1002: ("RGB", "RGB;16B"),
        0x0103: ("P", "P;1"), 0x0203: ("P", "P;2"), 0x0403: ("P", "P;4"), 0x0803: ("P", "P"),
        0x0804: ("LA", "LA"), 0x1004: ("RGBA", "LA;16B"), 0x0806: ("RGBA", "RGBA"), 0x1006: ("RGBA", "RGBA;16B"),
    ]

    /// Run the handler of one chunk. False when Pillow has no handler for the chunk type.
    private func call(_ head: ChunkHead) throws -> Bool {
        let length = head.length
        switch String(decoding: head.cid, as: UTF8.self) {
        case "IHDR":
            let s = try safeRead(length)
            if length < 13 { throw PNGFailure.message("Truncated IHDR chunk") }
            imSize = (data.u32be(s), data.u32be(s + 4))
            if let m = PNGReader.modes[Int(data[s + 8]) << 8 | Int(data[s + 9])] {
                imMode = m.0
                rawmode = m.1
                depth = Int(data[s + 8])
            }
            if data[s + 12] != 0 { info.interlace = true }
            if data[s + 11] != 0 { throw PNGFailure.syntax("unknown filter category") }
        case "IDAT":
            try dataChunk(at: head.pos)
        case "IEND":
            throw PNGFailure.eof("end of PNG image")
        case "PLTE":
            let s = try safeRead(length)
            if imMode == "P" { paletteBytes = Array(data[s..<s + max(0, length)]) }
        case "tRNS":
            let s = try safeRead(length)
            let body = Array(data[s..<s + max(0, length)])
            if imMode == "P" {
                // Pillow's pattern ends in "$", which also matches before one final newline.
                var probe = body[...]
                if probe.last == 0x0A { probe = probe.dropLast() }
                let zeros = probe.filter { $0 == 0 }.count
                if zeros == 1 && probe.allSatisfy({ $0 == 0 || $0 == 0xFF }) {
                    info.transparency = .index(body.firstIndex(of: 0)!)
                } else {
                    info.transparency = .alphas(body)
                }
            } else if imMode == "1" || imMode == "L" || imMode == "I;16" || imMode == "RGB" {
                if length < (imMode == "RGB" ? 6 : 2) { throw PNGFailure.message("Truncated tRNS chunk") }
                if imMode == "1" {
                    info.transparency = .gray(data.u16be(s) != 0 ? 255 : 0)
                } else if imMode == "RGB" {
                    info.transparency = .rgb(data.u16be(s), data.u16be(s + 2), data.u16be(s + 4))
                } else {
                    info.transparency = .gray(data.u16be(s))
                }
            }
        case "gAMA":
            _ = try safeRead(length)
            if length < 4 { throw PNGFailure.message("Truncated gAMA chunk") }
        case "cHRM":
            _ = try safeRead(length)
            if length < 32 { throw PNGFailure.message("Truncated cHRM chunk") }
        case "sRGB":
            _ = try safeRead(length)
            if length < 1 { throw PNGFailure.message("Truncated sRGB chunk") }
        case "pHYs":
            _ = try safeRead(length)
            if length < 9 { throw PNGFailure.message("Truncated pHYs chunk") }
        case "iCCP":
            let s = try safeRead(length)
            let body = data[s..<s + max(0, length)]
            let method = (body.firstIndex(of: 0) ?? s - 1) + 1
            guard method < body.endIndex else { throw PNGFailure.short }
            if data[method] != 0 {
                throw PNGFailure.syntax("Unknown compression method \(data[method]) in iCCP chunk")
            }
        case "tEXt", "zTXt", "iTXt", "eXIf":
            _ = try safeRead(length)
        case "acTL":
            let s = try safeRead(length)
            if length < 8 { throw PNGFailure.message("APNG contains truncated acTL chunk") }
            if imFrames != nil {
                imFrames = nil
                return true
            }
            let n = data.u32be(s)
            if n == 0 || n > 0x8000_0000 { return true }
            imFrames = n
        case "fcTL":
            let s = try safeRead(length)
            if length < 26 { throw PNGFailure.message("APNG contains truncated fcTL chunk") }
            let seq = data.u32be(s)
            if (seqNum == nil && seq != 0) || (seqNum != nil && seqNum! != seq - 1) {
                throw PNGFailure.syntax("APNG contains frame sequence errors")
            }
            seqNum = seq
            let w = data.u32be(s + 4)
            let h = data.u32be(s + 8)
            let px = data.u32be(s + 12)
            let py = data.u32be(s + 16)
            if px + w > imSize.0 || py + h > imSize.1 { throw PNGFailure.syntax("APNG contains invalid frames") }
            info.bbox = (px, py, px + w, py + h)
            info.disposal = Int(data[s + 24])
            info.blend = Int(data[s + 25])
        case "fdAT":
            if length < 4 { throw PNGFailure.message("APNG contains truncated fDAT chunk") }
            let s = try safeRead(4)
            let seq = data.u32be(s)
            if seqNum == nil || seqNum! != seq - 1 { throw PNGFailure.syntax("APNG contains frame sequence errors") }
            seqNum = seq
            try dataChunk(at: head.pos + 4)
        default:
            return false
        }
        return true
    }

    private func dataChunk(at offset: Int) throws {
        if let box = info.bbox {
            imTile = Tile(box: box, offset: offset)
        } else {
            if imFrames != nil { info.defaultImage = true }
            imTile = Tile(box: (0, 0, imSize.0, imSize.1), offset: offset)
        }
        throw PNGFailure.eof("image data found")
    }

    // MARK: Frames

    func seek(_ target: Int) throws {
        if target < 0 || target >= frames { throw PNGFailure.eof("attempt to seek outside sequence") }
        if target == frame { return }
        if target < frame { try seekInternal(0, rewind: true) }
        let last = frame
        do {
            var f = frame + 1
            while f <= target {
                try seekInternal(f, rewind: false)
                f += 1
            }
        } catch PNGFailure.eof {
            try seek(last)
            throw PNGFailure.eof("no more images in APNG file")
        }
    }

    private func seekInternal(_ target: Int, rewind: Bool) throws {
        if target == 0 {
            if rewind {
                pos = rewindPos
                info = saved.info
                imTile = saved.tile
                seqNum = saved.seq
                prepareIdat = rewindIdat
                im = nil
                tile = imTile
            }
            prevIm = nil
            disposeOp = info.disposal
            blendOp = info.blend
            frame = 0
        } else {
            if target != frame + 1 { throw PNGFailure.message("cannot seek to frame \(target)") }
            var dispose: FrameCanvas?
            if disposeOp == 1, let e = disposeExtent {
                dispose = FrameCanvas(mode: mode, width: e.x1 - e.x0, height: e.y1 - e.y0)
            } else if disposeOp == 2, let prev = prevIm, let e = disposeExtent {
                try PillowLimits.bombCheck(width: abs(e.x1 - e.x0), height: abs(e.y1 - e.y0))
                dispose = prev.cropped(e)
            }
            try load()
            if let d = dispose, d.area > 0, let e = disposeExtent { try im!.paste(d, e) }
            prevIm = im

            if prepareIdat != 0 {
                _ = try safeRead(prepareIdat)
                prepareIdat = 0
            }
            var frameStart = false
            while true {
                skip(4)
                guard let head = try? readChunk() else { break }
                if head.cid == PNGReader.iend { throw PNGFailure.eof("No more images in APNG file") }
                if head.cid == PNGReader.fcTL {
                    if frameStart { throw PNGFailure.syntax("APNG missing frame data") }
                    frameStart = true
                }
                do {
                    if try !call(head) { _ = try safeRead(head.length) }
                } catch PNGFailure.eof {
                    var length = head.length
                    if head.cid == PNGReader.fdAT {
                        length -= 4
                        if frameStart {
                            prepareIdat = length
                            break
                        }
                    }
                    _ = try safeRead(length)
                }
            }
            frame = target
            tile = imTile
            disposeOp = info.disposal
            blendOp = info.blend
            if tile == nil { throw PNGFailure.eof("image not found in APNG frame") }
        }
        if let box = info.bbox { disposeExtent = box }
        if prevIm == nil && disposeOp == 2 { disposeOp = 1 }
    }

    // MARK: Pixels

    /// `load()`: decode the current frame into the canvas when it is not there yet.
    func load() throws {
        guard let t = tile else {
            if im == nil { throw PNGFailure.message("cannot load this image") }
            return
        }
        if info.interlace { interlacedLoads += 1 }
        idat = prepareIdat
        if im == nil {
            var canvas = FrameCanvas(mode: mode, width: width, height: height)
            if mode == "P", let p = paletteBytes {
                do {
                    try canvas.putPalette(rgb: p)
                } catch let e as ImageDecodeError {
                    throw PNGFailure.message(e.message)
                }
            }
            im = canvas
        }
        pos = min(data.count, t.offset)
        // Pillow appends the interlace flag to the decoder arguments on every load of the file.
        if interlacedLoads > 1 {
            throw PNGFailure.message("function takes at most 3 arguments (\(interlacedLoads + 2) given)")
        }
        let xsize = t.box.x1 - t.box.x0
        let ysize = t.box.y1 - t.box.y0
        if xsize <= 0 || t.box.x1 > width || ysize <= 0 || t.box.y1 > height || t.box.x0 < 0 || t.box.y0 < 0 {
            throw PNGFailure.message("tile cannot extend outside image")
        }

        // The data chunks `load_read` would hand to the decoder, and why the supply ends.
        var stream = [UInt8]()
        var feeds: [Int] = []
        var ending: PNGFailure?
        gather: while true {
            while idat == 0 {
                skip(4)
                let head: ChunkHead
                do {
                    head = try readChunk()
                } catch let failure as PNGFailure {
                    ending = failure
                    break gather
                }
                let name = String(decoding: head.cid, as: UTF8.self)
                if name != "IDAT" && name != "DDAT" && name != "fdAT" {
                    queue.append(head)
                    break gather
                }
                if name == "fdAT" {
                    do {
                        _ = try call(head)
                    } catch PNGFailure.eof {
                    } catch let failure as PNGFailure {
                        ending = failure
                        break gather
                    }
                    idat = head.length - 4
                } else {
                    idat = head.length
                }
            }
            let start = pos
            skip(idat)
            stream.append(contentsOf: data[start..<pos])
            // One read hands the decoder at most 64 KiB of a chunk.
            var fed = start
            while fed < pos {
                fed = min(pos, fed + 65536)
                feeds.append(stream.count - (pos - fed))
            }
            if pos == start {
                // A read at the end of the file comes back empty, which stops the load at once.
                idat = 0
                ending = PNGFailure.message(CodecStatus.truncated(0).message)
                break
            }
            idat = 0
        }

        let status = decodeRows(stream, feeds: feeds, box: t.box)
        if status == PNGReader.needsData {
            if let ending {
                if case .short = ending { throw PNGFailure.message("image file is truncated") }
                throw ending
            }
            throw PNGFailure.message(CodecStatus.truncated(0).message)
        }
        tile = nil
        if let ending, case .short = ending {
        } else if let ending, case .syntax(let text) = ending, text.hasPrefix("broken PNG file (chunk") {
        } else if let ending, queue.isEmpty {
            throw ending
        }
        try loadEnd()
        if status < 0 { throw PNGFailure.message(CodecStatus.error(status).message) }
    }

    private static let needsData = 1

    /// The "zip" decoder over the whole data stream. Returns 0 when the decoder finished, a codec
    /// status below zero when it gave up, and `needsData` when it would wait for more input.
    private func decodeRows(_ stream: [UInt8], feeds: [Int], box: Box) -> Int {
        let xsize = box.x1 - box.x0
        let ysize = box.y1 - box.y0
        let bits: Int
        switch rawmode {
        case "1", "P;1": bits = 1
        case "L;2", "P;2": bits = 2
        case "L;4", "P;4": bits = 4
        case "L", "P": bits = 8
        case "I;16B", "LA": bits = 16
        case "RGB": bits = 24
        case "LA;16B", "RGBA": bits = 32
        case "RGB;16B": bits = 48
        default: bits = 64
        }
        let bpp = (bits + 7) / 8
        // Rows in stream order: pixel count, first column, column step, canvas row, first of a pass.
        var rows: [(count: Int, x0: Int, dx: Int, y: Int, first: Bool)] = []
        if info.interlace {
            // The interlaced decoder ignores the tile offset.
            let passes = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
            for (x0, y0, dx, dy) in passes {
                let count = (xsize - x0 + dx - 1) / dx
                if count <= 0 { continue }
                var y = y0
                var first = true
                while y < ysize {
                    rows.append((count, x0, dx, y, first))
                    first = false
                    y += dy
                }
            }
        } else {
            for y in 0..<ysize { rows.append((xsize, box.x0, 1, box.y0 + y, false)) }
        }
        var expected = 0
        for r in rows { expected += 1 + (r.count * bits + 7) / 8 }
        let inflated = Inflate.decode(stream, format: .zlib, limit: expected)
        var raw = inflated.output
        let maxRow = (xsize * bits + 7) / 8
        var previous = [UInt8](repeating: 0, count: maxRow + 1)
        var used = 0
        var done = 0
        var status = 0
        let canvasWidth = width
        let pixelSize = im!.pixelSize
        let mode = rawmode
        let scale = mode == "1" ? 255 : (mode == "L;2" ? 85 : (mode == "L;4" ? 17 : 1))
        raw.withUnsafeMutableBufferPointer { buf in
            im!.px.withUnsafeMutableBufferPointer { dst in
                previous.withUnsafeMutableBufferPointer { prev in
                    for r in rows {
                        let rowLen = (r.count * bits + 7) / 8
                        if used + 1 + rowLen > buf.count { break }
                        if r.first {
                            for i in 0...maxRow { prev[i] = 0 }
                        }
                        let row = buf.baseAddress! + used + 1
                        switch buf[used] {
                        case 0:
                            break
                        case 1:
                            var i = bpp
                            while i < rowLen {
                                row[i] = row[i] &+ row[i - bpp]
                                i += 1
                            }
                        case 2:
                            for i in 0..<rowLen { row[i] = row[i] &+ prev[i] }
                        case 3:
                            for i in 0..<rowLen {
                                let a = i >= bpp ? Int(row[i - bpp]) : 0
                                row[i] = row[i] &+ UInt8((a + Int(prev[i])) / 2)
                            }
                        case 4:
                            for i in 0..<rowLen {
                                let a = i >= bpp ? Int(row[i - bpp]) : 0
                                let b = Int(prev[i])
                                let c = i >= bpp ? Int(prev[i - bpp]) : 0
                                let pa = abs(b - c)
                                let pb = abs(a - c)
                                let pc = abs(a + b - 2 * c)
                                row[i] = row[i] &+ UInt8((pa <= pb && pa <= pc) ? a : (pb <= pc ? b : c))
                            }
                        default:
                            status = CodecStatus.unknown
                        }
                        if status != 0 { return }
                        var d = (r.y * canvasWidth + r.x0) * pixelSize
                        let step = r.dx * pixelSize
                        if bits < 8 {
                            let mask = (1 << bits) - 1
                            for i in 0..<r.count {
                                let bit = i * bits
                                let v = (Int(row[bit >> 3]) >> (8 - bits - (bit & 7))) & mask
                                dst[d] = UInt8(v * scale)
                                d += step
                            }
                        } else {
                            var s = 0
                            for _ in 0..<r.count {
                                switch bits {
                                case 8:
                                    dst[d] = row[s]
                                case 16:
                                    if pixelSize == 2 {
                                        dst[d] = row[s + 1]
                                        dst[d + 1] = row[s]
                                    } else {
                                        dst[d] = row[s]
                                        dst[d + 1] = row[s]
                                        dst[d + 2] = row[s]
                                        dst[d + 3] = row[s + 1]
                                    }
                                case 24:
                                    dst[d] = row[s]
                                    dst[d + 1] = row[s + 1]
                                    dst[d + 2] = row[s + 2]
                                    dst[d + 3] = 255
                                case 32:
                                    if mode == "RGBA" {
                                        dst[d] = row[s]
                                        dst[d + 1] = row[s + 1]
                                        dst[d + 2] = row[s + 2]
                                        dst[d + 3] = row[s + 3]
                                    } else {
                                        dst[d] = row[s]
                                        dst[d + 1] = row[s]
                                        dst[d + 2] = row[s]
                                        dst[d + 3] = row[s + 2]
                                    }
                                case 48:
                                    dst[d] = row[s]
                                    dst[d + 1] = row[s + 2]
                                    dst[d + 2] = row[s + 4]
                                    dst[d + 3] = 255
                                default:
                                    dst[d] = row[s]
                                    dst[d + 1] = row[s + 2]
                                    dst[d + 2] = row[s + 4]
                                    dst[d + 3] = row[s + 6]
                                }
                                s += bpp
                                d += step
                            }
                        }
                        for i in 0..<rowLen { prev[i] = row[i] }
                        used += 1 + rowLen
                        done += 1
                    }
                }
            }
        }
        if status != 0 { return status }
        // The decoder sees the stream one read at a time and stops as soon as the last row is out,
        // so what matters is the state of the stream after the read that completes the output.
        func afterRead(producing target: Int) -> Inflate.Result {
            var low = 0
            var high = feeds.count - 1
            var found = inflated
            while low < high {
                let mid = (low + high) / 2
                let part = Inflate.decode(Array(stream[0..<feeds[mid]]), format: .zlib, limit: expected)
                if part.output.count >= target {
                    high = mid
                    found = part
                } else {
                    low = mid + 1
                }
            }
            return found
        }
        if done == rows.count {
            if !inflated.failed { return 0 }
            return afterRead(producing: expected).failed ? CodecStatus.broken : 0
        }
        if inflated.failed { return CodecStatus.broken }
        // A stream that ends on a row boundary stops the decoder when the end arrives in the read
        // that completes the row; rows it did not reach stay as they were.
        if inflated.finished && used == inflated.output.count && afterRead(producing: used).finished { return 0 }
        return PNGReader.needsData
    }

    private func loadEnd() throws {
        if idat != 0 { skip(idat) }
        while true {
            skip(4)
            guard let head = try? readChunk() else { break }
            if head.cid == PNGReader.iend { break }
            if head.cid == PNGReader.fcTL && animated {
                prepareIdat = 0
                queue.append(head)
                break
            }
            do {
                if try !call(head) { _ = try safeRead(head.length) }
            } catch PNGFailure.eof {
                _ = try safeRead(head.cid == PNGReader.fdAT ? head.length - 4 : head.length)
            }
        }
        guard animated, var prev = prevIm, prev.area > 0, blendOp == 1, let extent = disposeExtent else { return }
        do {
            var updated = im!.cropped(extent)
            let mask: FrameCanvas
            if im!.mode == "RGB", case .rgb(let r, let g, let b)? = info.transparency {
                var m = try updated.converted(to: "RGBA")
                var i = 0
                let key = (UInt8(r & 0xFF), UInt8(g & 0xFF), UInt8(b & 0xFF))
                while i < m.px.count {
                    if m.px[i] == key.0 && m.px[i + 1] == key.1 && m.px[i + 2] == key.2 { m.px[i + 3] = 0 }
                    i += 4
                }
                mask = m
            } else {
                if im!.mode == "P", let t = info.transparency {
                    if case .alphas(let a) = t { try updated.putPaletteAlphas(a) }
                    if case .index(let index) = t { try updated.putPaletteAlpha(index, 0) }
                }
                mask = try updated.converted(to: "RGBA")
            }
            try prev.paste(updated, extent, mask: mask)
        } catch let e as ImageDecodeError {
            throw PNGFailure.message(e.message)
        }
        prevIm = prev
        im = prev
    }

    /// The loaded frame as a decoded image.
    func image() throws -> DecodedImage {
        try load()
        let canvas = im!
        var out = DecodedImage(
            format: "PNG", mode: mode, width: width, height: height, channels: 1, pixels: [],
            palette: mode == "P" ? paletteBytes : nil, transparency: nil, bitDepth: depth)
        switch info.transparency {
        case .index(let i)?:
            out.transparency = .palette([UInt8](repeating: 255, count: i) + [0])
        case .alphas(let a)?:
            out.transparency = .palette(a)
        case .gray(let v)?:
            out.transparency = .gray(v)
        case .rgb(let r, let g, let b)?:
            // Pillow compares the low byte of each tRNS sample with the 8-bit pixel.
            out.transparency = .rgb(r & 0xFF, g & 0xFF, b & 0xFF)
        case nil:
            break
        }
        switch mode {
        case "I;16":
            var samples = [UInt16](repeating: 0, count: width * height)
            for i in 0..<samples.count { samples[i] = UInt16(canvas.px[i * 2]) | UInt16(canvas.px[i * 2 + 1]) << 8 }
            out.samples16 = samples
        case "LA":
            var px = [UInt8](repeating: 0, count: width * height * 2)
            for i in 0..<width * height {
                px[i * 2] = canvas.px[i * 4]
                px[i * 2 + 1] = canvas.px[i * 4 + 3]
            }
            out.channels = 2
            out.pixels = px
        case "RGB":
            out.channels = 3
            out.pixels = canvas.compact(channels: 3)
        case "RGBA":
            out.channels = 4
            out.pixels = canvas.px
        default:
            out.pixels = canvas.px
        }
        return out
    }
}

/// APNG entry points over `PNGReader`.
public enum APNG {
    /// True when the file is a PNG that declares an animation before its first image data.
    public static func isAnimated(_ data: [UInt8]) -> Bool {
        guard let reader = try? PNGReader(data) else { return false }
        return reader.frames > 1
    }

    /// The first frame as Pillow loads it, with Pillow's open and load failures.
    static func decodeFirst(_ data: [UInt8], maxPixels: Int?) throws -> DecodedImage {
        let reader: PNGReader
        do {
            reader = try PNGReader(data)
        } catch let failure as PNGFailure {
            throw APNG.openError(failure)
        }
        try PillowLimits.bombCheck(width: reader.width, height: reader.height)
        try PillowLimits.pixelCap(width: reader.width, height: reader.height, maxPixels: maxPixels)
        do {
            return try reader.image()
        } catch let failure as PNGFailure {
            throw failure.error
        }
    }

    /// `Image.open` reports a file its plugin refuses as unidentified.
    static func openError(_ failure: PNGFailure) -> ImageDecodeError {
        switch failure {
        case .syntax, .short: return ImageDecodeError("cannot identify image file")
        default: return failure.error
        }
    }
}
