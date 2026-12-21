/// BMP reader. Follows Pillow's BmpImagePlugin field by field, so the mode, the palette handling
/// and the failure cases match the reference engine.
public enum BMP {
    public static func isBMP(_ data: [UInt8]) -> Bool {
        data.starts(withBytes: [0x42, 0x4D])
    }

    /// What Pillow knows after `Image.open`, before any pixel is read.
    struct Plan {
        var width = 0
        var height = 0
        var bits = 0
        var compression = 0
        var mode = ""
        var rawmode = ""
        var rle = false
        var rle4 = false
        var stride = 0
        var direction = -1
        /// Where pixel data starts.
        var offset = 0
        /// Palette bytes as stored, `padding` bytes per entry in B, G, R order.
        var paletteBytes: [UInt8] = []
        var padding = 4
    }

    /// Declared size, or nil when Pillow cannot open the file.
    public static func declaredSize(_ data: [UInt8]) -> (width: Int, height: Int)? {
        guard let plan = try? open(data) else { return nil }
        return (plan.width, plan.height)
    }

    public static func decode(_ data: [UInt8], maxPixels: Int? = nil) throws -> DecodedImage {
        let plan: Plan
        do {
            plan = try open(data)
        } catch let failure as OpenFailure {
            throw failure.error
        }
        try PillowLimits.pixelCap(width: plan.width, height: plan.height, maxPixels: maxPixels)
        return try load(data, plan)
    }

    private static let masks32: [[UInt32]: String] = [
        [0xFF0000, 0xFF00, 0xFF, 0x0]: "BGRX",
        [0xFF00_0000, 0xFF0000, 0xFF00, 0x0]: "XBGR",
        [0xFF00_0000, 0xFF00, 0xFF, 0x0]: "BGXR",
        [0xFF00_0000, 0xFF0000, 0xFF00, 0xFF]: "ABGR",
        [0xFF, 0xFF00, 0xFF0000, 0xFF00_0000]: "RGBA",
        [0xFF0000, 0xFF00, 0xFF, 0xFF00_0000]: "BGRA",
        [0xFF00_0000, 0xFF00, 0xFF, 0xFF0000]: "BGAR",
        [0x0, 0x0, 0x0, 0x0]: "BGRA",
    ]

    static func open(_ data: [UInt8]) throws -> Plan {
        guard isBMP(data), data.count >= 18 else { throw OpenFailure.notIdentified }
        var offset = data.u32le(10)
        let headerSize = data.u32le(14)
        let bodySize = headerSize - 4
        // ImageFile._safe_read: a short header is an error, not a different format.
        if bodySize > 0 && data.count - 18 < bodySize { throw OpenFailure.message("Truncated File Read") }
        let h = Array(data[18..<18 + max(0, bodySize)])
        var pos = 18 + max(0, bodySize)
        var plan = Plan()
        var colors = 0
        var masks: [UInt32] = []

        switch headerSize {
        case 12:
            plan.width = h.u16le(0)
            plan.height = h.u16le(2)
            plan.bits = h.u16le(6)
            plan.compression = 0
            plan.padding = 3
        case 40, 52, 56, 64, 108, 124:
            let flip = h[7] == 0xFF
            plan.direction = flip ? 1 : -1
            plan.width = h.u32le(0)
            let rawHeight = h.u32le(4)
            plan.height = flip ? (1 << 32) - rawHeight : rawHeight
            plan.bits = h.u16le(10)
            plan.compression = h.u32le(12)
            colors = h.u32le(28)
            plan.padding = 4
            if plan.compression == 3 {
                if h.count >= 48 {
                    for i in 0..<3 { masks.append(UInt32(h.u32le(36 + i * 4))) }
                    masks.append(h.count >= 52 ? UInt32(h.u32le(48)) : 0)
                } else {
                    // A 40-byte header keeps its three masks right after it.
                    guard pos + 12 <= data.count else { throw OpenFailure.notIdentified }
                    for i in 0..<3 { masks.append(UInt32(data.u32le(pos + i * 4))) }
                    masks.append(0)
                    pos += 12
                }
            }
        default:
            throw OpenFailure.message("Unsupported BMP header type (\(headerSize))")
        }

        let bits = plan.bits
        if colors == 0 && bits <= 16 { colors = 1 << bits }
        if offset == 14 + headerSize && bits <= 8 { offset += plan.padding * colors }

        switch bits {
        case 1: (plan.mode, plan.rawmode) = ("P", "P;1")
        case 4: (plan.mode, plan.rawmode) = ("P", "P;4")
        case 8: (plan.mode, plan.rawmode) = ("P", "P")
        case 16: (plan.mode, plan.rawmode) = ("RGB", "BGR;15")
        case 24: (plan.mode, plan.rawmode) = ("RGB", "BGR")
        case 32: (plan.mode, plan.rawmode) = ("RGB", "BGRX")
        default: throw OpenFailure.message("Unsupported BMP pixel depth (\(bits))")
        }

        switch plan.compression {
        case 3:
            let bad = OpenFailure.message("Unsupported BMP bitfields layout")
            let rgb = Array(masks[0..<3])
            if bits == 32, let raw = masks32[masks] {
                plan.rawmode = raw
                if raw.contains("A") { plan.mode = "RGBA" }
            } else if bits == 24, rgb == [0xFF0000, 0xFF00, 0xFF] {
                plan.rawmode = "BGR"
            } else if bits == 16, rgb == [0xF800, 0x7E0, 0x1F] {
                plan.rawmode = "BGR;16"
            } else if bits == 16, rgb == [0x7C00, 0x3E0, 0x1F] {
                plan.rawmode = "BGR;15"
            } else {
                throw bad
            }
        case 0:
            break
        case 1, 2:
            plan.rle = true
            plan.rle4 = plan.compression == 2
        default:
            throw OpenFailure.message("Unsupported BMP compression (\(plan.compression))")
        }

        if plan.mode == "P" {
            if !(colors > 0 && colors <= 65536) {
                throw OpenFailure.message("Unsupported BMP Palette size (\(colors))")
            }
            let padding = plan.padding
            let end = min(data.count, pos + padding * colors)
            let palette = Array(data[min(pos, end)..<end])
            pos = max(pos, end)
            // A palette that is exactly black/white, or an exact gray ramp, is dropped.
            var grayscale = true
            for ind in 0..<colors {
                let val = UInt8(truncatingIfNeeded: colors == 2 ? ind * 255 : ind)
                let at = ind * padding
                if at + 3 > palette.count || palette[at] != val || palette[at + 1] != val || palette[at + 2] != val {
                    grayscale = false
                    break
                }
            }
            if grayscale {
                plan.mode = colors <= 2 ? "1" : "L"
                plan.rawmode = plan.mode
            } else {
                plan.paletteBytes = palette
            }
        }

        if !plan.rle { plan.stride = ((plan.width * bits + 31) >> 3) & ~3 }
        plan.offset = offset != 0 ? offset : pos

        if plan.width <= 0 || plan.height <= 0 { throw OpenFailure.notIdentified }
        if let text = PillowLimits.bombMessage(width: plan.width, height: plan.height) {
            throw OpenFailure.message(text)
        }
        return plan
    }

    private static func load(_ data: [UInt8], _ plan: Plan) throws -> DecodedImage {
        var palette: [UInt8]?
        if plan.mode == "P" {
            let entries = plan.paletteBytes.count / plan.padding
            if entries > 256 { throw ImageDecodeError("invalid palette size") }
            var rgb = [UInt8](repeating: 0, count: entries * 3)
            for i in 0..<entries {
                rgb[i * 3] = plan.paletteBytes[i * plan.padding + 2]
                rgb[i * 3 + 1] = plan.paletteBytes[i * plan.padding + 1]
                rgb[i * 3 + 2] = plan.paletteBytes[i * plan.padding]
            }
            palette = rgb
        }
        let w = plan.width
        let h = plan.height
        let channels = RawUnpacker.channels(mode: plan.mode) ?? 1
        let target = TileTarget(width: w, height: h, channels: channels)
        var pixels: [UInt8]

        if plan.rle {
            let indexes = rleDecode(data, plan)
            let rawmode = plan.mode == "1" || plan.mode == "L" ? "L" : "P"
            guard let unpacker = RawUnpacker.find(mode: plan.mode, rawmode: rawmode) else {
                throw ImageDecodeError("unknown raw mode for given image mode")
            }
            if indexes.count < w * h { throw ImageDecodeError("not enough image data") }
            pixels = [UInt8](repeating: 0, count: w * h * channels)
            _ = try decodeRawTile(
                data: indexes, offset: 0, unpacker: unpacker, stride: 0, ystep: plan.direction,
                box: (0, 0, w, h), into: &pixels, target: target)
        } else {
            guard let unpacker = RawUnpacker.find(mode: plan.mode, rawmode: plan.rawmode) else {
                throw ImageDecodeError("unknown raw mode for given image mode")
            }
            // Measure before allocating, so a header that claims a huge canvas over a short file costs nothing.
            let rowBytes = unpacker.rowBytes(w)
            let skip = plan.stride - rowBytes
            let available = max(0, data.count - plan.offset)
            if available == 0 { throw CodecStatus.truncated(0) }
            if skip < 0 { throw CodecStatus.error(CodecStatus.config) }
            let rows = min(h, (available + skip) / (rowBytes + skip))
            if rows < h {
                var consumed = rows * (rowBytes + skip)
                if consumed > available { consumed -= skip }
                throw CodecStatus.truncated(available - consumed)
            }
            pixels = [UInt8](repeating: 0, count: w * h * channels)
            let status = try decodeRawTile(
                data: data, offset: plan.offset, unpacker: unpacker, stride: plan.stride, ystep: plan.direction,
                box: (0, 0, w, h), into: &pixels, target: target)
            if status < 0 { throw CodecStatus.error(status) }
        }
        return DecodedImage(
            format: "BMP", mode: plan.mode, width: w, height: h, channels: channels, pixels: pixels,
            palette: palette, bitDepth: plan.bits)
    }

    /// Pillow's BmpRleDecoder: one index per pixel, in file row order.
    private static func rleDecode(_ file: [UInt8], _ plan: Plan) -> [UInt8] {
        let xsize = plan.width
        let (destLength, overflow) = plan.width.multipliedReportingOverflow(by: plan.height)
        let limit = overflow ? Int.max : destLength
        var out = [UInt8]()
        var fd = ByteReader(file, at: min(plan.offset, file.count))
        var x = 0
        while out.count < limit {
            guard let count = fd.byte(), let byte = fd.byte() else { break }
            var numPixels = Int(count)
            if numPixels != 0 {
                // Encoded run. A run that overshoots the row is cut at the row end.
                if x + numPixels > xsize { numPixels = max(0, xsize - x) }
                if plan.rle4 {
                    let first = byte >> 4
                    let second = byte & 0x0F
                    for index in 0..<numPixels { out.append(index % 2 == 0 ? first : second) }
                } else {
                    out.append(contentsOf: repeatElement(byte, count: numPixels))
                }
                x += numPixels
            } else if byte == 0 {
                while out.count % xsize != 0 { out.append(0) }
                x = 0
            } else if byte == 1 {
                break
            } else if byte == 2 {
                let delta = fd.read(2)
                if delta.count < 2 { break }
                let jump = Int(delta[0]) + Int(delta[1]) * xsize
                out.append(contentsOf: repeatElement(0, count: min(limit - out.count, jump)))
                x = out.count % xsize
            } else {
                // Absolute run, padded in the file to a 16-bit boundary.
                let dataCount = min(limit - out.count, Int(byte))
                let byteCount = plan.rle4 ? (dataCount + 1) / 2 : dataCount
                let run = fd.read(byteCount)
                if plan.rle4 {
                    for (i, b) in run.enumerated() {
                        out.append(b >> 4)
                        if i * 2 + 1 < dataCount { out.append(b & 0x0F) }
                    }
                } else {
                    out.append(contentsOf: run)
                }
                if run.count < byteCount || out.count == limit { break }
                x += Int(byte)
                if fd.pos % 2 != 0 { fd.skip(1) }
            }
        }
        return out
    }
}
