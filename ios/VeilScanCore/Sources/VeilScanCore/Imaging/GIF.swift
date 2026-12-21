/// GIF reader. A port of Pillow's GifImagePlugin state machine and its LZW decoder, so the first
/// frame comes back as "P" or "L" and later frames as the composited "RGB" or "RGBA" images
/// Pillow holds after `seek`.
public enum GIF {
    public static func isGIF(_ data: [UInt8]) -> Bool {
        data.starts(withBytes: Array("GIF87a".utf8)) || data.starts(withBytes: Array("GIF89a".utf8))
    }

    public static func declaredSize(_ data: [UInt8]) -> (width: Int, height: Int)? {
        guard let reader = try? GIFReader(data) else { return nil }
        return (reader.width, reader.height)
    }

    public static func decode(_ data: [UInt8], maxPixels: Int? = nil) throws -> DecodedImage {
        let reader = try GIFReader(data)
        try PillowLimits.pixelCap(width: reader.width, height: reader.height, maxPixels: maxPixels)
        return try reader.load()
    }
}

/// Failures of the GIF state machine, sorted the way Python sorts them.
enum GIFFailure: Error {
    /// `EOFError`: there is no such frame.
    case endOfFrames(String)
    /// An index or unpack error on short data, with Python's text.
    case shortData(String)

    static let index = GIFFailure.shortData("index out of range")

    /// `struct.unpack_from` of a 16-bit value at `offset` in a buffer of `count` bytes.
    static func unpack(_ offset: Int, _ count: Int) -> GIFFailure {
        .shortData(
            "unpack_from requires a buffer of at least \(offset + 2) bytes for unpacking 2 bytes at offset "
                + "\(offset) (actual buffer size is \(count))")
    }
    /// Any error whose text Pillow reports as is.
    case message(String)

    var error: ImageDecodeError {
        switch self {
        case .endOfFrames(let text): return ImageDecodeError(text)
        case .shortData(let text): return ImageDecodeError(text)
        case .message(let text): return ImageDecodeError(text)
        }
    }
}

/// Resumable LZW decoder, fed the way `ImageFile.load` feeds Pillow's GifDecode.c.
struct GIFLZW {
    static let bufferSize = 4096
    static let tableSize = 4096
    static let maxBits = 12

    let bits: Int
    let transparency: Int
    let xsize: Int
    let ysize: Int
    let xoff: Int
    let yoff: Int

    var state = 0
    var errcode = 0
    var x = 0
    var y = 0
    var interlace: Int
    var step = 1
    var clear = 0
    var end = 0
    var next = 0
    var codesize = 0
    var codemask = 0
    var bitbuffer = 0
    var bitcount = 0
    var blocksize = 0
    var lastcode = 0
    var lastdata: UInt8 = 0
    var link = [Int16](repeating: 0, count: GIFLZW.tableSize)
    var suffix = [UInt8](repeating: 0, count: GIFLZW.tableSize)
    var stack = [UInt8](repeating: 0, count: GIFLZW.bufferSize)

    init(bits: Int, interlace: Bool, transparency: Int, box: FrameCanvas.Box) {
        self.bits = bits
        self.interlace = interlace ? 1 : 0
        self.transparency = transparency
        xoff = box.x0
        yoff = box.y0
        xsize = box.x1 - box.x0
        ysize = box.y1 - box.y0
    }

    /// Advance a row. False when the image is complete.
    private mutating func newline() -> Bool {
        x = 0
        y += step
        while y >= ysize {
            switch interlace {
            case 1:
                y = 4
                interlace = 2
            case 2:
                step = 4
                y = 2
                interlace = 3
            case 3:
                step = 2
                y = 1
                interlace = 0
            default:
                return false
            }
        }
        return true
    }

    /// Consume bytes `start..<start + count` of `data`. Returns the number of bytes used, or -1 when
    /// the image is complete or the stream is broken (`errcode` tells which).
    mutating func decode(
        _ data: UnsafeBufferPointer<UInt8>, start: Int, count: Int, into px: UnsafeMutableBufferPointer<UInt8>,
        canvasWidth: Int
    ) -> Int {
        var ptr = start
        var bytes = count
        if state == 0 {
            if bits < 0 || bits > GIFLZW.maxBits {
                errcode = CodecStatus.config
                return -1
            }
            clear = 1 << bits
            end = clear + 1
            step = interlace != 0 ? 8 : 1
            state = 1
        }
        while true {
            if state == 1 {
                next = clear + 2
                codesize = bits + 1
                codemask = (1 << codesize) - 1
                state = 2
            }
            while bitcount < codesize {
                if blocksize > 0 {
                    bitbuffer |= Int(data[ptr]) << bitcount
                    ptr += 1
                    bytes -= 1
                    blocksize -= 1
                    bitcount += 8
                } else {
                    // A block is taken only when all of it is in the buffer.
                    if bytes < 1 { return ptr - start }
                    let c = Int(data[ptr])
                    if bytes < c + 1 { return ptr - start }
                    blocksize = c
                    ptr += 1
                    bytes -= 1
                }
            }
            var c = bitbuffer & codemask
            bitbuffer >>= codesize
            bitcount -= codesize

            if c == clear {
                if state != 2 { state = 1 }
                continue
            }
            if c == end { break }

            var sp = GIFLZW.bufferSize
            var single = false
            if state == 2 {
                // The first code after a clear is a literal.
                if c > clear {
                    errcode = CodecStatus.broken
                    return -1
                }
                lastdata = UInt8(truncatingIfNeeded: c)
                lastcode = c
                state = 3
                single = true
            } else {
                let thiscode = c
                if c > next {
                    errcode = CodecStatus.broken
                    return -1
                }
                if c == next {
                    sp -= 1
                    stack[sp] = lastdata
                    c = lastcode
                }
                while c >= clear {
                    if sp <= 0 || c >= GIFLZW.tableSize {
                        errcode = CodecStatus.broken
                        return -1
                    }
                    sp -= 1
                    stack[sp] = suffix[c]
                    c = Int(link[c])
                }
                lastdata = UInt8(truncatingIfNeeded: c)
                if next < GIFLZW.tableSize {
                    suffix[next] = lastdata
                    link[next] = Int16(lastcode)
                    if next == codemask && codesize < GIFLZW.maxBits {
                        codesize += 1
                        codemask = (1 << codesize) - 1
                    }
                    next += 1
                }
                lastcode = thiscode
            }

            if y >= ysize {
                errcode = CodecStatus.overrun
                return -1
            }
            // The string is the last byte followed by the stacked bytes.
            var out = (y + yoff) * canvasWidth + xoff + x
            var first = true
            var i = single ? 0 : GIFLZW.bufferSize - sp
            while first || i > 0 {
                let v: UInt8
                if first {
                    v = lastdata
                    first = false
                } else {
                    v = stack[sp]
                    sp += 1
                    i -= 1
                }
                if Int(v) != transparency { px[out] = v }
                out += 1
                x += 1
                if x >= xsize {
                    if !newline() { return -1 }
                    out = (y + yoff) * canvasWidth + xoff
                }
            }
        }
        return ptr - start
    }
}

/// One GIF file positioned on a frame, mirroring `GifImageFile`.
final class GIFReader {
    private let data: [UInt8]
    private var fp: ByteReader

    /// Pillow's `im.mode`, which can differ from the storage mode of the canvas.
    private(set) var mode = ""
    private(set) var width = 0
    private(set) var height = 0
    private var canvas: FrameCanvas?
    /// Palette to realize on the canvas at the next load, as `Image.palette` with its dirty flag.
    private var pendingPalette: [UInt8]?
    private var infoTransparency: Int?
    private var infoBackground: Int?
    private var globalPalette: [UInt8]?
    private var rewind = 0
    private var knownFrames: Int?

    private var frame = -1
    private var dataOffset = 0
    private var dispose: FrameCanvas?
    private var disposeExtent: FrameCanvas.Box?
    private var disposalMethod = 0
    private var framePalette: [UInt8]?
    private var frameTransparency: Int?
    private var previous: FrameCanvas?
    private var tile: (box: FrameCanvas.Box, offset: Int, bits: Int, interlace: Bool, transparency: Int)?

    init(_ data: [UInt8]) throws {
        self.data = data
        fp = ByteReader(data)
        do {
            try open()
        } catch let failure as GIFFailure {
            // An error Pillow turns into SyntaxError means another plugin is tried, and none takes a GIF.
            if case .message(let text) = failure { throw ImageDecodeError(text) }
            throw ImageDecodeError("cannot identify image file")
        }
        if width <= 0 || height <= 0 { throw ImageDecodeError("cannot identify image file") }
        try PillowLimits.bombCheck(width: width, height: height)
    }

    /// A palette is kept only when it is not the identity gray ramp.
    private func paletteNeeded(_ p: [UInt8]) throws -> Bool {
        var i = 0
        while i < p.count {
            // The comparison chain stops at the first mismatch, so a short tail only fails when reached.
            if i / 3 != Int(p[i]) { return true }
            if i + 1 >= p.count { throw GIFFailure.index }
            if p[i] != p[i + 1] { return true }
            if i + 2 >= p.count { throw GIFFailure.index }
            if p[i + 1] != p[i + 2] { return true }
            i += 3
        }
        return false
    }

    private func open() throws {
        let s = fp.read(13)
        guard GIF.isGIF(s) else { throw GIFFailure.index }
        guard s.count >= 11 else { throw GIFFailure.index }
        width = s.u16le(6)
        height = s.u16le(8)
        let flags = s[10]
        let bits = Int(flags & 7) + 1
        if flags & 128 != 0 {
            guard s.count >= 12 else { throw GIFFailure.index }
            infoBackground = Int(s[11])
            let p = fp.read(3 << bits)
            if try paletteNeeded(p) { globalPalette = p }
        }
        rewind = fp.pos
        try seekInternal(0)
    }

    /// One sub-block, or nil for the terminator or the end of the file.
    private func dataBlock() -> [UInt8]? {
        guard let n = fp.byte(), n != 0 else { return nil }
        return fp.read(Int(n))
    }

    private func skipBlocks() {
        while let block = dataBlock(), !block.isEmpty {}
    }

    /// `n_frames`: walk the frame headers to the end, then return to the current frame.
    func frameCount() throws -> Int {
        if let knownFrames { return knownFrames }
        let current = frame
        do {
            while true { try seekInternal(frame + 1, updateImage: false) }
        } catch GIFFailure.endOfFrames {
            knownFrames = frame + 1
        }
        try seek(current)
        return knownFrames!
    }

    func seek(_ index: Int) throws {
        if index < 0 { throw GIFFailure.endOfFrames("attempt to seek outside sequence") }
        if let knownFrames, index >= knownFrames {
            throw GIFFailure.endOfFrames("attempt to seek outside sequence")
        }
        if frame == index { return }
        if index < frame {
            canvas = nil
            try seekInternal(0)
        }
        let last = frame
        do {
            var f = frame + 1
            while f <= index {
                try seekInternal(f)
                f += 1
            }
        } catch GIFFailure.endOfFrames {
            try seek(last)
            throw GIFFailure.endOfFrames("no more images in GIF file")
        }
    }

    private func rgb(_ color: Int) -> [UInt8] {
        guard let pal = framePalette else {
            let v = UInt8(truncatingIfNeeded: color)
            return [v, v, v]
        }
        var c = color
        if c * 3 + 3 > pal.count { c = 0 }
        if c * 3 + 3 > pal.count { return [0, 0, 0] }
        return Array(pal[c * 3..<c * 3 + 3])
    }

    private func seekInternal(_ target: Int, updateImage: Bool = true) throws {
        if target == 0 {
            dataOffset = 0
            dispose = nil
            frame = -1
            fp.pos = rewind
            disposalMethod = 0
        } else if tile != nil && updateImage {
            // The previous frame has to be composited before this one is read.
            let status = try loadPixels()
            if status < 0 { throw GIFFailure.message(CodecStatus.error(status).message) }
            try wrap { try realizePalette() }
        }
        if target != frame + 1 { throw GIFFailure.message("cannot seek to frame \(target)") }

        if dataOffset != 0 {
            fp.pos = dataOffset
            skipBlocks()
            dataOffset = 0
        }

        var s = fp.byte()
        if s == nil || s == 0x3B { throw GIFFailure.endOfFrames("no more images in GIF file") }

        // nil: no local palette. Empty: a local palette that is the identity ramp.
        var localPalette: [UInt8]?
        var hasLocal = false
        var transparency: Int?
        var interlace: Bool?
        var extent: FrameCanvas.Box = (0, 0, 0, 0)
        var bits = 0
        while true {
            if s == nil { s = fp.byte() }
            guard let marker = s, marker != 0x3B else { break }
            if marker == 0x21 {
                guard let label = fp.byte() else { throw GIFFailure.index }
                let block = dataBlock()
                if label == 249, let block {
                    guard block.count >= 1 else { throw GIFFailure.index }
                    let flags = block[0]
                    if flags & 1 != 0 {
                        guard block.count >= 4 else { throw GIFFailure.index }
                        transparency = Int(block[3])
                    }
                    guard block.count >= 3 else { throw GIFFailure.unpack(1, block.count) }
                    let disposeBits = Int(flags & 0b0001_1100) >> 2
                    // An unspecified disposal keeps the method of the frame before.
                    if disposeBits != 0 { disposalMethod = disposeBits }
                } else if label == 254 {
                    var b = block
                    while let current = b, !current.isEmpty { b = dataBlock() }
                    s = nil
                    continue
                } else if label == 255, target == 0, let block {
                    if block.starts(withBytes: Array("NETSCAPE2.0".utf8)) { _ = dataBlock() }
                }
                skipBlocks()
            } else if marker == 0x2C {
                let d = fp.read(9)
                for offset in [0, 2, 4, 6] where d.count < offset + 2 { throw GIFFailure.unpack(offset, d.count) }
                guard d.count >= 9 else { throw GIFFailure.index }
                let x0 = d.u16le(0)
                let y0 = d.u16le(2)
                let x1 = x0 + d.u16le(4)
                let y1 = y0 + d.u16le(6)
                if (x1 > width || y1 > height) && updateImage {
                    let size = (max(x1, width), max(y1, height))
                    if let text = PillowLimits.bombMessage(width: size.0, height: size.1) {
                        throw GIFFailure.message(text)
                    }
                    width = size.0
                    height = size.1
                }
                extent = (x0, y0, x1, y1)
                let flags = d[8]
                interlace = flags & 64 != 0
                if flags & 128 != 0 {
                    let p = fp.read(3 << (Int(flags & 7) + 1))
                    hasLocal = true
                    localPalette = try paletteNeeded(p) ? p : nil
                }
                guard let b = fp.byte() else { throw GIFFailure.index }
                bits = Int(b)
                dataOffset = fp.pos
                break
            }
            s = nil
        }
        guard let interlace else { throw GIFFailure.endOfFrames("image not found in GIF frame") }
        frame = target
        if !updateImage { return }

        tile = nil
        if let dispose, dispose.area > 0, let disposeExtent, canvas != nil {
            try wrap { try canvas!.paste(dispose, disposeExtent) }
        }

        framePalette = hasLocal ? localPalette : globalPalette
        frameTransparency = transparency
        if target == 0 {
            mode = framePalette != nil ? "P" : "L"
            if hasLocal && localPalette != nil {
                pendingPalette = localPalette
            } else {
                pendingPalette = globalPalette
            }
        } else if mode == "P" {
            // Later frames are composited in true color.
            try wrap {
                if let t = infoTransparency {
                    try canvas!.putPaletteAlpha(t, 0)
                    canvas = try canvas!.converted(to: "RGBA")
                    mode = "RGBA"
                    infoTransparency = nil
                } else {
                    mode = "RGB"
                    canvas = try canvas!.converted(to: "RGB")
                }
            }
        }

        dispose = nil
        disposeExtent = extent
        if disposalMethod >= 2 {
            let w = extent.x1 - extent.x0
            let h = extent.y1 - extent.y0
            let trueColor = mode == "RGB" || mode == "RGBA"
            if disposalMethod == 2 {
                if let text = PillowLimits.bombMessage(width: w, height: h) { throw GIFFailure.message(text) }
                // Restore to background: the transparent index when there is one.
                if let color = infoTransparency ?? transparency {
                    if trueColor {
                        dispose = FrameCanvas(mode: "RGBA", width: w, height: h, ink: rgb(color) + [0])
                    } else {
                        dispose = FrameCanvas(mode: "P", width: w, height: h, ink: [UInt8(color)])
                    }
                } else {
                    let color = infoBackground ?? 0
                    if trueColor {
                        dispose = FrameCanvas(mode: "RGB", width: w, height: h, ink: rgb(color) + [255])
                    } else {
                        dispose = FrameCanvas(mode: "P", width: w, height: h, ink: [UInt8(color)])
                    }
                }
            } else if let canvas {
                if let text = PillowLimits.bombMessage(width: abs(w), height: abs(h)) {
                    throw GIFFailure.message(text)
                }
                dispose = canvas.cropped(extent)
            } else if let t = transparency {
                if let text = PillowLimits.bombMessage(width: w, height: h) { throw GIFFailure.message(text) }
                if trueColor {
                    dispose = FrameCanvas(mode: "RGBA", width: w, height: h, ink: rgb(t) + [0])
                } else {
                    dispose = FrameCanvas(mode: "P", width: w, height: h, ink: [UInt8(t)])
                }
            }
        }

        var tileTransparency = -1
        if let t = transparency {
            if target == 0 {
                infoTransparency = t
            } else if mode != "RGB" && mode != "RGBA" {
                tileTransparency = t
            }
        }
        tile = (extent, dataOffset, bits, interlace, tileTransparency)
    }

    private func wrap(_ body: () throws -> Void) throws {
        do {
            try body()
        } catch let error as ImageDecodeError {
            throw GIFFailure.message(error.message)
        }
    }

    /// `Image.load`: put a pending palette on the canvas.
    private func realizePalette() throws {
        if canvas != nil, let p = pendingPalette {
            try canvas!.putPalette(rgb: p)
            pendingPalette = nil
        }
    }

    /// `ImageFile.load` for the current frame. Returns the codec status of the tile.
    private func loadPixels() throws -> Int {
        guard let tile else {
            if canvas == nil { throw GIFFailure.message("cannot load this image") }
            try wrap { try realizePalette() }
            return 0
        }
        try wrap { try realizePalette() }

        // load_prepare
        let tempMode = framePalette != nil ? "P" : "L"
        previous = nil
        if frame == 0 {
            if let t = frameTransparency {
                canvas = FrameCanvas(mode: tempMode, width: width, height: height, ink: [UInt8(t)])
            }
        } else if mode == "RGB" || mode == "RGBA" {
            previous = canvas
            if let pal = framePalette {
                var fresh = FrameCanvas(mode: "P", width: width, height: height, ink: [UInt8(frameTransparency ?? 0)])
                try wrap { try fresh.putPalette(rgb: pal) }
                canvas = fresh
            } else {
                canvas = nil
            }
        }
        if previous == nil, let current = canvas, current.width != width || current.height != height {
            var expanded = FrameCanvas(mode: current.mode, width: width, height: height)
            if let pal = framePalette { try wrap { try expanded.putPalette(rgb: pal) } }
            try wrap { try expanded.paste(current, (0, 0, current.width, current.height)) }
            canvas = expanded
        }
        mode = tempMode
        framePalette = nil
        if canvas == nil { canvas = FrameCanvas(mode: mode, width: width, height: height) }
        if mode == "P" { try wrap { try realizePalette() } }

        // The tile, fed in 64 KiB reads like ImageFile.load.
        let box = tile.box
        let xsize = box.x1 - box.x0
        let ysize = box.y1 - box.y0
        if xsize <= 0 || box.x1 > canvas!.width || ysize <= 0 || box.y1 > canvas!.height {
            throw GIFFailure.message("tile cannot extend outside image")
        }
        var lzw = GIFLZW(bits: tile.bits, interlace: tile.interlace, transparency: tile.transparency, box: box)
        var readPos = tile.offset
        var start = readPos
        let total = data.count
        let canvasWidth = canvas!.width
        var truncatedAt: Int?
        data.withUnsafeBufferPointer { src in
            canvas!.px.withUnsafeMutableBufferPointer { dst in
                while true {
                    let chunkEnd = min(total, readPos + 65536)
                    if chunkEnd <= readPos {
                        truncatedAt = readPos - start
                        return
                    }
                    readPos = chunkEnd
                    let n = lzw.decode(src, start: start, count: readPos - start, into: dst, canvasWidth: canvasWidth)
                    if n < 0 { return }
                    start += n
                }
            }
        }
        if let truncatedAt { throw GIFFailure.message(CodecStatus.truncated(truncatedAt).message) }
        self.tile = nil

        // load_end
        if frame != 0, var prev = previous {
            try wrap {
                if prev.width != width || prev.height != height {
                    var expanded: FrameCanvas
                    if frameTransparency != nil {
                        expanded = FrameCanvas(mode: "RGBA", width: width, height: height)
                    } else {
                        var indexed = FrameCanvas(mode: "P", width: width, height: height)
                        try indexed.putPalette(rgb: try canvas!.paletteRGB())
                        expanded = try indexed.converted(to: "RGB")
                    }
                    try expanded.paste(prev, (0, 0, prev.width, prev.height))
                    prev = expanded
                }
                var frameImage: FrameCanvas
                if let t = frameTransparency {
                    if mode == "L" {
                        frameImage = try canvas!.convertedTransparent(gray: t)
                    } else {
                        try canvas!.putPaletteAlpha(t, 0)
                        frameImage = try canvas!.converted(to: "RGBA")
                    }
                } else {
                    frameImage = try canvas!.converted(to: "RGB")
                }
                guard let extent = disposeExtent else { throw ImageDecodeError("images do not match") }
                frameImage = frameImage.cropped(extent)
                canvas = prev
                mode = prev.mode
                if frameImage.mode == "LA" || frameImage.mode == "RGBA" {
                    try canvas!.paste(frameImage, extent, mask: frameImage)
                } else {
                    try canvas!.paste(frameImage, extent)
                }
            }
            previous = nil
        }
        return lzw.errcode
    }

    /// Load the current frame and hand it back the way Pillow's image object reads after `load()`.
    func load() throws -> DecodedImage {
        do {
            let status = try loadPixels()
            if status < 0 { throw GIFFailure.message(CodecStatus.error(status).message) }
            try wrap { try realizePalette() }
        } catch let failure as GIFFailure {
            throw failure.error
        }
        guard let canvas else { throw ImageDecodeError("cannot load this image") }
        switch mode {
        case "P":
            var image = DecodedImage(
                format: "GIF", mode: "P", width: width, height: height, channels: 1, pixels: canvas.px)
            if canvas.palette != nil {
                image.palette = try canvas.paletteRGB()
                if let t = infoTransparency {
                    image.transparency = .palette([UInt8](repeating: 255, count: t) + [0])
                }
            } else {
                // An "L" canvas read as "P": Pillow converts it as gray.
                if infoTransparency != nil { throw ImageDecodeError("image has no palette") }
                image.palette = (0..<256).flatMap { v -> [UInt8] in [UInt8(v), UInt8(v), UInt8(v)] }
            }
            return image
        case "L":
            var image = DecodedImage(
                format: "GIF", mode: "L", width: width, height: height, channels: 1, pixels: canvas.px)
            // A gray frame can still sit on a palette, which Pillow applies when converting to RGB.
            if canvas.palette != nil { image.palette = try canvas.paletteRGB() }
            if let t = infoTransparency { image.transparency = .gray(t) }
            return image
        case "RGB":
            return DecodedImage(
                format: "GIF", mode: "RGB", width: width, height: height, channels: 3,
                pixels: canvas.compact(channels: 3))
        default:
            return DecodedImage(
                format: "GIF", mode: "RGBA", width: width, height: height, channels: 4, pixels: canvas.px)
        }
    }
}
