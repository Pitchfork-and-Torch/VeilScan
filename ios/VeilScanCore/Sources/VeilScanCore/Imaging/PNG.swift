/// PNG reader. Sample layout and mode names follow Pillow, so pixel values match the
/// reference engine bit for bit.
public enum PNG {
    public static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    public struct Chunk: Sendable {
        /// Four type bytes as Latin-1 text, for example "IHDR".
        public var type: String
        /// Offset of the length field.
        public var offset: Int
        /// Offset of the first payload byte.
        public var dataStart: Int
        /// Declared payload length.
        public var length: Int
        /// False when the payload or CRC runs past the end of the file.
        public var complete: Bool
        /// True when the stored CRC matches. False for an incomplete chunk.
        public var crcOK: Bool

        public var dataEnd: Int { dataStart + length }
    }

    public struct Header: Equatable, Sendable {
        public var width: Int
        public var height: Int
        public var bitDepth: Int
        public var colorType: Int
        public var interlace: Int
    }

    public struct Options: Sendable {
        /// Check the CRC of every chunk before the first IDAT, as Pillow does.
        public var verifyCRC = true
        /// Fill rows the data does not reach with zeros instead of failing.
        public var allowTruncated = false
        /// Refuse an image whose declared size is above this many pixels.
        public var maxPixels: Int? = nil

        public init(verifyCRC: Bool = true, allowTruncated: Bool = false, maxPixels: Int? = nil) {
            self.verifyCRC = verifyCRC
            self.allowTruncated = allowTruncated
            self.maxPixels = maxPixels
        }
    }

    public static func isPNG(_ data: [UInt8]) -> Bool {
        data.starts(withBytes: signature)
    }

    /// Walk the chunk list. Stops at the first chunk whose header does not fit in the file.
    public static func chunks(_ data: [UInt8]) -> [Chunk] {
        guard isPNG(data) else { return [] }
        var out: [Chunk] = []
        var i = 8
        while i + 8 <= data.count {
            let length = data.u32be(i)
            let type = Array(data[i + 4..<i + 8]).latin1String()
            let start = i + 8
            let end = start + length
            let complete = end + 4 <= data.count
            var ok = false
            if complete {
                let crc = CRC32.checksum(data[i + 4..<end])
                ok = crc == UInt32(data.u32be(end))
            }
            out.append(
                Chunk(type: type, offset: i, dataStart: start, length: length, complete: complete, crcOK: ok))
            if !complete { break }
            i = end + 4
        }
        return out
    }

    public static func header(_ data: [UInt8]) -> Header? {
        guard isPNG(data), data.count >= 33, data.hasBytes(Array("IHDR".utf8), at: 12) else { return nil }
        return Header(
            width: data.u32be(16), height: data.u32be(20), bitDepth: Int(data[24]), colorType: Int(data[25]),
            interlace: Int(data[28]))
    }

    /// Pillow mode and channel count for a (bit depth, color type) pair. Nil when Pillow rejects the pair.
    static func layout(bitDepth: Int, colorType: Int) -> (mode: String, samples: Int)? {
        switch (bitDepth, colorType) {
        case (1, 0): return ("1", 1)
        case (2, 0), (4, 0), (8, 0): return ("L", 1)
        case (16, 0): return ("I;16", 1)
        case (8, 2), (16, 2): return ("RGB", 3)
        case (1, 3), (2, 3), (4, 3), (8, 3): return ("P", 1)
        case (8, 4): return ("LA", 2)
        case (16, 4): return ("RGBA", 2)
        case (8, 6), (16, 6): return ("RGBA", 4)
        default: return nil
        }
    }

    public static func decode(_ data: [UInt8], options: Options = Options()) throws -> DecodedImage {
        guard isPNG(data) else { throw ImageDecodeError("not a PNG file") }
        var header: Header?
        var palette: [UInt8]?
        var transparency: DecodedImage.Transparency?
        var idat = [UInt8]()
        var sawIDAT = false
        var mode = ""

        for chunk in chunks(data) {
            if !chunk.complete {
                if header != nil && chunk.type == "IDAT" && chunk.dataStart <= data.count {
                    sawIDAT = true
                    idat.append(contentsOf: data[chunk.dataStart..<data.count])
                }
                break
            }
            if !sawIDAT && chunk.type != "IDAT" && options.verifyCRC && !chunk.crcOK {
                throw ImageDecodeError("broken PNG file (bad header checksum in \(chunk.type))")
            }
            let body = chunk.dataStart..<chunk.dataEnd
            switch chunk.type {
            case "IHDR":
                guard chunk.length >= 13 else { throw ImageDecodeError("truncated IHDR chunk") }
                let s = chunk.dataStart
                let h = Header(
                    width: data.u32be(s), height: data.u32be(s + 4), bitDepth: Int(data[s + 8]),
                    colorType: Int(data[s + 9]), interlace: Int(data[s + 12]))
                guard let l = layout(bitDepth: h.bitDepth, colorType: h.colorType) else {
                    throw ImageDecodeError("unknown PNG mode")
                }
                if data[s + 11] != 0 { throw ImageDecodeError("unknown filter category") }
                mode = l.mode
                header = h
            case "PLTE":
                if mode == "P" { palette = Array(data[body]) }
            case "tRNS":
                let s = chunk.dataStart
                if mode == "P" {
                    transparency = .palette(Array(data[body]))
                } else if mode == "1" || mode == "L" || mode == "I;16" {
                    if chunk.length >= 2 { transparency = .gray(data.u16be(s)) }
                } else if mode == "RGB" {
                    if chunk.length >= 6 {
                        transparency = .rgb(data.u16be(s), data.u16be(s + 2), data.u16be(s + 4))
                    }
                }
            case "IDAT":
                if header == nil { throw ImageDecodeError("IDAT before IHDR") }
                sawIDAT = true
                idat.append(contentsOf: data[body])
            case "IEND":
                break
            default:
                if sawIDAT && chunk.type != "IDAT" {
                    // Later ancillary chunks do not change the pixels.
                    continue
                }
            }
            if chunk.type == "IEND" { break }
        }

        guard let header, sawIDAT else { throw ImageDecodeError("cannot identify image file") }
        guard header.width > 0, header.height > 0 else { throw ImageDecodeError("image has no pixels") }
        if let cap = options.maxPixels, header.width * header.height > cap {
            throw ImageDecodeError("image size \(header.width)x\(header.height) is over the pixel limit")
        }
        if header.interlace > 1 { throw ImageDecodeError("unknown interlace method") }
        return try unpack(
            header: header, mode: mode, idat: idat, palette: palette, transparency: transparency, options: options)
    }

    // Adam7: start x, start y, step x, step y.
    private static let adam7: [(Int, Int, Int, Int)] = [
        (0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2),
    ]

    /// Sub-images of a frame: the whole picture, or the Adam7 passes that hold pixels.
    static func passes(
        _ header: Header
    ) -> (bitsPerPixel: Int, passes: [(w: Int, h: Int, x0: Int, y0: Int, dx: Int, dy: Int)], rawSize: Int) {
        let w = header.width
        let h = header.height
        let fileSamples: Int
        switch header.colorType {
        case 0, 3: fileSamples = 1
        case 2: fileSamples = 3
        case 4: fileSamples = 2
        default: fileSamples = 4
        }
        let bitsPerPixel = fileSamples * header.bitDepth
        var passes: [(w: Int, h: Int, x0: Int, y0: Int, dx: Int, dy: Int)] = []
        if header.interlace == 1 {
            for (x0, y0, dx, dy) in adam7 {
                let pw = (w - x0 + dx - 1) / dx
                let ph = (h - y0 + dy - 1) / dy
                if pw > 0 && ph > 0 { passes.append((pw, ph, x0, y0, dx, dy)) }
            }
        } else {
            passes.append((w, h, 0, 0, 1, 1))
        }
        var expected = 0
        for p in passes { expected += p.h * (1 + (p.w * bitsPerPixel + 7) / 8) }
        return (bitsPerPixel, passes, expected)
    }

    private static func unpack(
        header: Header, mode: String, idat: [UInt8], palette: [UInt8]?,
        transparency: DecodedImage.Transparency?, options: Options
    ) throws -> DecodedImage {
        let expected = passes(header).rawSize
        let inflated = Inflate.decode(idat, format: .zlib, limit: expected)
        var raw = inflated.output
        if raw.count < expected {
            if inflated.failed && !options.allowTruncated {
                throw ImageDecodeError("broken data stream when reading image file")
            }
            if !options.allowTruncated {
                throw ImageDecodeError("image file is truncated")
            }
            raw.append(contentsOf: [UInt8](repeating: 0, count: expected - raw.count))
        }
        return try unpack(header: header, mode: mode, raw: &raw, palette: palette, transparency: transparency)
    }

    /// Unfilter and unpack scanlines that are already inflated. `raw` holds every row of every
    /// pass and is unfiltered in place.
    static func unpack(
        header: Header, mode: String, raw: inout [UInt8], palette: [UInt8]?,
        transparency: DecodedImage.Transparency?
    ) throws -> DecodedImage {
        let w = header.width
        let h = header.height
        let depth = header.bitDepth
        let (bitsPerPixel, passes, _) = passes(header)
        let bytesPerPixel = max(1, bitsPerPixel / 8)

        // Unfilter every pass in place, then scatter samples into one packed canvas.
        let canvasRow = (w * bitsPerPixel + 7) / 8
        var canvas = [UInt8](repeating: 0, count: canvasRow * h)
        var failure: String?
        raw.withUnsafeMutableBufferPointer { buf in
            canvas.withUnsafeMutableBufferPointer { dst in
                var pos = 0
                for p in passes {
                    let rowBytes = (p.w * bitsPerPixel + 7) / 8
                    var prev = 0
                    var hasPrev = false
                    for row in 0..<p.h {
                        let filter = buf[pos]
                        let start = pos + 1
                        switch filter {
                        case 0:
                            break
                        case 1:
                            var i = bytesPerPixel
                            while i < rowBytes {
                                buf[start + i] = buf[start + i] &+ buf[start + i - bytesPerPixel]
                                i += 1
                            }
                        case 2:
                            if hasPrev {
                                for i in 0..<rowBytes { buf[start + i] = buf[start + i] &+ buf[prev + i] }
                            }
                        case 3:
                            for i in 0..<rowBytes {
                                let a = i >= bytesPerPixel ? Int(buf[start + i - bytesPerPixel]) : 0
                                let b = hasPrev ? Int(buf[prev + i]) : 0
                                buf[start + i] = buf[start + i] &+ UInt8((a + b) >> 1)
                            }
                        case 4:
                            for i in 0..<rowBytes {
                                let left = i >= bytesPerPixel
                                let a = left ? Int(buf[start + i - bytesPerPixel]) : 0
                                let b = hasPrev ? Int(buf[prev + i]) : 0
                                let c = (left && hasPrev) ? Int(buf[prev + i - bytesPerPixel]) : 0
                                let pa = abs(b - c)
                                let pb = abs(a - c)
                                let pc = abs(a + b - 2 * c)
                                let pred = (pa <= pb && pa <= pc) ? a : (pb <= pc ? b : c)
                                buf[start + i] = buf[start + i] &+ UInt8(pred)
                            }
                        default:
                            failure = "broken data stream when reading image file"
                            return
                        }
                        let y = p.y0 + row * p.dy
                        if p.dx == 1 && p.dy == 1 {
                            let d = y * canvasRow
                            for i in 0..<rowBytes { dst[d + i] = buf[start + i] }
                        } else if bitsPerPixel >= 8 {
                            for col in 0..<p.w {
                                let d = y * canvasRow + (p.x0 + col * p.dx) * bytesPerPixel
                                let s = start + col * bytesPerPixel
                                for k in 0..<bytesPerPixel { dst[d + k] = buf[s + k] }
                            }
                        } else {
                            let mask = (1 << bitsPerPixel) - 1
                            for col in 0..<p.w {
                                let sBit = col * bitsPerPixel
                                let v = (Int(buf[start + sBit / 8]) >> (8 - bitsPerPixel - sBit % 8)) & mask
                                let dBit = (p.x0 + col * p.dx) * bitsPerPixel
                                let shift = 8 - bitsPerPixel - dBit % 8
                                let di = y * canvasRow + dBit / 8
                                dst[di] = (dst[di] & ~UInt8(mask << shift)) | UInt8(v << shift)
                            }
                        }
                        prev = start
                        hasPrev = true
                        pos = start + rowBytes
                    }
                }
            }
        }
        if let failure { throw ImageDecodeError(failure) }

        let n = w * h
        var image = DecodedImage(
            format: "PNG", mode: mode, width: w, height: h, channels: 1, pixels: [],
            palette: palette, transparency: transparency, bitDepth: depth)

        switch (depth, header.colorType) {
        case (8, 0), (8, 3):
            image.pixels = canvas
        case (8, 2):
            image.channels = 3
            image.pixels = canvas
        case (8, 4):
            image.channels = 2
            image.pixels = canvas
        case (8, 6):
            image.channels = 4
            image.pixels = canvas
        case (1, _), (2, _), (4, _):
            // Gray samples widen to 0..255. Palette indexes stay as they are.
            let scale = header.colorType == 3 ? 1 : 255 / ((1 << depth) - 1)
            let mask = (1 << depth) - 1
            var out = [UInt8](repeating: 0, count: n)
            for y in 0..<h {
                let rowStart = y * canvasRow
                for x in 0..<w {
                    let bit = x * depth
                    let v = (Int(canvas[rowStart + bit / 8]) >> (8 - depth - bit % 8)) & mask
                    out[y * w + x] = UInt8(v * scale)
                }
            }
            image.pixels = out
        case (16, 0):
            var out = [UInt16](repeating: 0, count: n)
            for i in 0..<n { out[i] = UInt16(canvas[i * 2]) << 8 | UInt16(canvas[i * 2 + 1]) }
            image.samples16 = out
        case (16, 2), (16, 6):
            // Pillow keeps the high byte of each 16-bit sample.
            let ch = header.colorType == 2 ? 3 : 4
            var out = [UInt8](repeating: 0, count: n * ch)
            for i in 0..<n * ch { out[i] = canvas[i * 2] }
            image.channels = ch
            image.pixels = out
        case (16, 4):
            // Pillow opens 16-bit gray with alpha as RGBA from the two high bytes.
            var out = [UInt8](repeating: 0, count: n * 4)
            for i in 0..<n {
                let l = canvas[i * 4]
                out[i * 4] = l
                out[i * 4 + 1] = l
                out[i * 4 + 2] = l
                out[i * 4 + 3] = canvas[i * 4 + 2]
            }
            image.channels = 4
            image.pixels = out
        default:
            throw ImageDecodeError("unknown PNG mode")
        }
        return image
    }
}
