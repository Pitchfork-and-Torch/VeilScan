/// Load pixels for hunt without destroying palette indices or alpha.
/// Port of `veilscan.hunt.image`.
///
/// The declared size is read from the header before any decode, so a file that
/// declares a huge canvas costs nothing. PNG pixels are decoded from an
/// in-memory copy that holds only the chunks a decoder needs, with fresh CRCs,
/// so a large text chunk or a stale CRC cannot switch the pixel passes off.
/// The input bytes are never modified.
public enum HuntImage {
    public static let pngMagic: [UInt8] = PNG.signature

    private static let maxExifChunk = 1 << 20

    /// Frame header facts of a JPEG: size, coding process, and where scan data starts.
    public struct JPEGFrame: Equatable, Sendable {
        public var width: Int
        public var height: Int
        public var progressive: Bool
        /// First byte after the SOS header, or nil when the file has no scan.
        public var scanOffset: Int?
        /// Offset of the SOF marker.
        public var sofOffset: Int
    }

    /// Rows of pixel data a BMP holds past its declared height.
    public struct BMPHiddenRows: Sendable {
        public var width: Int
        /// Declared height.
        public var height: Int
        /// Rows past the declared height.
        public var extra: Int
        /// RGB of the hidden rows, top row first. Nil unless the file is uncompressed 24 or 32 bit.
        public var hidden: Raster?
        /// RGB of every row the file holds. Nil unless the file is uncompressed 24 or 32 bit.
        public var full: Raster?
    }

    /// `width * height` that saturates instead of trapping on a hostile header.
    @inlinable
    public static func area(_ width: Int, _ height: Int) -> Int {
        let (v, over) = width.multipliedReportingOverflow(by: height)
        return over ? Int.max : v
    }

    // MARK: - PNG

    @inline(__always)
    private static func tag(_ a: Character, _ b: Character, _ c: Character, _ d: Character) -> UInt32 {
        UInt32(a.asciiValue!) << 24 | UInt32(b.asciiValue!) << 16 | UInt32(c.asciiValue!) << 8 | UInt32(d.asciiValue!)
    }

    private static let tagIHDR = tag("I", "H", "D", "R")
    private static let tagPLTE = tag("P", "L", "T", "E")
    private static let tagTRNS = tag("t", "R", "N", "S")
    private static let tagIDAT = tag("I", "D", "A", "T")
    private static let tagIEND = tag("I", "E", "N", "D")
    private static let tagEXIF = tag("e", "X", "I", "f")
    private static let tagACTL = tag("a", "c", "T", "L")
    private static let tagFCTL = tag("f", "c", "T", "L")
    private static let tagFDAT = tag("f", "d", "A", "T")

    /// PNG bytes with pixel chunks only and recomputed CRCs. Not a PNG: returned as is.
    ///
    /// `frames` keeps the APNG control and frame chunks. `ihdr` replaces the 13-byte
    /// IHDR body, for a rebuilt copy with a corrected size.
    ///
    /// A tail that does not parse as a chunk is kept unchanged, so a truncated
    /// file still fails to decode the way it did before.
    public static func pngPixelCopy(_ data: [UInt8], frames: Bool = false, ihdr: [UInt8]? = nil) -> [UInt8] {
        guard data.starts(withBytes: pngMagic) else { return data }
        var out = pngMagic
        out.reserveCapacity(data.count)
        var pos = 8
        let n = data.count
        while pos + 8 <= n {
            let length = data.u32be(pos)
            let ctype = UInt32(truncatingIfNeeded: data.u32be(pos + 4))
            let end = pos + 12 + length
            if end > n { break }
            // eXIf carries the orientation; the rest decide pixel values.
            var keep =
                ctype == tagIHDR || ctype == tagPLTE || ctype == tagTRNS || ctype == tagIDAT || ctype == tagIEND
                || ctype == tagEXIF
            if frames && (ctype == tagACTL || ctype == tagFCTL || ctype == tagFDAT) { keep = true }
            if keep && !(ctype == tagEXIF && length > maxExifChunk) {
                var body = Array(data[pos + 4..<pos + 8 + length])
                if ctype == tagIHDR, let ihdr, length == 13 {
                    body = Array(data[pos + 4..<pos + 8]) + ihdr
                }
                out.append(contentsOf: data[pos..<pos + 4])
                out.append(contentsOf: body)
                let crc = CRC32.checksum(body)
                out.append(UInt8(crc >> 24))
                out.append(UInt8((crc >> 16) & 0xFF))
                out.append(UInt8((crc >> 8) & 0xFF))
                out.append(UInt8(crc & 0xFF))
            }
            pos = end
            if ctype == tagIEND { return out }
        }
        out.append(contentsOf: data[pos...])
        return out
    }

    // MARK: - JPEG

    public static func jpegFrame(_ data: [UInt8]) -> JPEGFrame? {
        guard data.starts(withBytes: [0xFF, 0xD8]) else { return nil }
        var i = 2
        let n = data.count
        var frame: JPEGFrame?
        while i + 4 <= n {
            if data[i] != 0xFF {
                i += 1
                continue
            }
            let marker = data[i + 1]
            if marker == 0xFF {
                i += 1
                continue
            }
            if marker == 0x00 || marker == 0x01 || marker == 0xD8 || (marker >= 0xD0 && marker <= 0xD7) {
                i += 2
                continue
            }
            if marker == 0xD9 { break }
            let seglen = data.u16be(i + 2)
            if seglen < 2 { break }
            if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2) && seglen >= 8 && i + 9 <= n && frame == nil {
                frame = JPEGFrame(
                    width: data.u16be(i + 7), height: data.u16be(i + 5), progressive: marker == 0xC2,
                    scanOffset: nil, sofOffset: i)
            }
            if marker == 0xDA {
                if frame != nil { frame!.scanOffset = min(n, i + 2 + seglen) }
                break
            }
            i += 2 + seglen
        }
        return frame
    }

    /// (width, height) when the scan data cannot fill the declared frame.
    ///
    /// Huffman coding spends at least two bits on every 8x8 luma block in a
    /// sequential scan (one DC code, one end-of-block code) and at least one bit
    /// in a progressive one. A file with fewer scan bytes than that was cut
    /// short or had its height edited.
    public static func jpegDataShort(_ data: [UInt8]) -> (width: Int, height: Int)? {
        guard let frame = jpegFrame(data), let scanOffset = frame.scanOffset else { return nil }
        let width = frame.width
        let height = frame.height
        if width <= 0 || height <= 0 { return nil }
        let blocks = ((width + 7) / 8) * ((height + 7) / 8)
        let needBits = blocks * (frame.progressive ? 1 : 2)
        let haveBits = (data.count - scanOffset) * 8
        return haveBits < needBits ? (width, height) : nil
    }

    // MARK: - Size and gate

    /// (width, height) from the header. No pixel decode.
    public static func declaredSize(_ data: [UInt8]) -> (width: Int, height: Int)? {
        if data.starts(withBytes: pngMagic) && data.count >= 24 && data.hasBytes(Array("IHDR".utf8), at: 12) {
            return (data.u32be(16), data.u32be(20))
        }
        if let frame = jpegFrame(data) {
            return (frame.width, frame.height)
        }
        return otherDeclaredSize(data)
    }

    /// Reason the pixel passes must not run, or nil. Records the skip on the budget.
    public static func pixelGate(_ data: [UInt8], budget: HuntBudget?) -> String? {
        guard let (width, height) = declaredSize(data) else { return nil }
        if let budget, area(width, height) > budget.maxPixels {
            let why = "declared \(width)x\(height) is over max_pixels \(budget.maxPixels)"
            budget.skip("pixel passes", why)
            return why
        }
        if jpegDataShort(data) != nil {
            let why = "JPEG scan data is too short for the declared \(width)x\(height)"
            budget?.skip("pixel passes", why)
            return why
        }
        return nil
    }

    /// Size of a format other than PNG and JPEG, as the decoder reports it.
    private static func otherDeclaredSize(_ data: [UInt8]) -> (width: Int, height: Int)? {
        ImageCodec.declaredSize(data)
    }

    /// First frame of a file, upright, the way the reference loader sees it.
    private static func openForPixels(_ data: [UInt8]) throws -> DecodedImage {
        if data.starts(withBytes: pngMagic) {
            let opened = try openPNG(data)
            var image = opened.image
            // The hunt loader keeps an eXIf chunk the container walk can stop before.
            if let exif = opened.exif {
                image = transposed(image, orientation: try exifOrientation(exif))
            }
            if let why = opened.convertError { throw ImageDecodeError(why) }
            return image
        }
        var image = try ImageCodec.decode(data)
        if let orientation = try EXIF.orientationChecked(in: data) {
            image = image.exifTransposed(orientation)
        }
        return image
    }

    // MARK: - Pixels

    /// (palette index or nil, RGBA or nil, notes) for the first frame of a file.
    public static func loadHuntImage(
        _ data: [UInt8], budget: HuntBudget? = nil
    ) -> (index: Raster?, rgba: Raster?, notes: [String]) {
        if let why = pixelGate(data, budget: budget) {
            return (nil, nil, ["pixel passes skipped: \(why)"])
        }
        do {
            let image = try openForPixels(pngPixelCopy(data))
            let (index, rgba, notes) = imageArrays(image)
            return (index, rgba, notes)
        } catch {
            return (nil, nil, ["pixel load failed: \(error)"])
        }
    }

    /// (palette index or nil, RGBA) of a PNG held in memory, or nil when it does not decode.
    /// No orientation is applied.
    public static func decodePNGArrays(_ data: [UInt8]) -> (index: Raster?, rgba: Raster)? {
        guard let opened = try? openPNG(data), opened.convertError == nil else { return nil }
        let (index, rgba, _) = imageArrays(opened.image)
        return (index, rgba)
    }

    /// (palette index or nil, RGBA, notes) for one decoded frame.
    public static func imageArrays(_ image: DecodedImage) -> (index: Raster?, rgba: Raster, notes: [String]) {
        var notes: [String] = []
        let w = image.width
        let h = image.height
        let n = w * h
        var index: Raster?
        if image.mode == "P" {
            index = Raster(width: w, height: h, channels: 1, pixels: image.pixels)
        }
        let rgba: Raster
        switch image.mode {
        case "RGBA":
            rgba = Raster(width: w, height: h, channels: 4, pixels: image.pixels)
        case "RGB":
            // A tRNS color is not applied here: the reference stacks an opaque alpha plane.
            var out = [UInt8](repeating: 255, count: n * 4)
            image.pixels.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    var s = 0
                    var d = 0
                    for _ in 0..<n {
                        dst[d] = src[s]
                        dst[d + 1] = src[s + 1]
                        dst[d + 2] = src[s + 2]
                        s += 3
                        d += 4
                    }
                }
            }
            rgba = Raster(width: w, height: h, channels: 4, pixels: out)
        case "P":
            rgba = image.rgba()
            notes.append("Paletted: index LSB is separate from this RGBA expand.")
        case "L":
            var out = [UInt8](repeating: 255, count: n * 4)
            image.pixels.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    var d = 0
                    for i in 0..<n {
                        let g = src[i]
                        dst[d] = g
                        dst[d + 1] = g
                        dst[d + 2] = g
                        d += 4
                    }
                }
            }
            rgba = Raster(width: w, height: h, channels: 4, pixels: out)
        case "LA":
            var out = [UInt8](repeating: 255, count: n * 4)
            image.pixels.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    var d = 0
                    for i in 0..<n {
                        let g = src[i * 2]
                        dst[d] = g
                        dst[d + 1] = g
                        dst[d + 2] = g
                        dst[d + 3] = src[i * 2 + 1]
                        d += 4
                    }
                }
            }
            rgba = Raster(width: w, height: h, channels: 4, pixels: out)
        case "1", "I;16":
            // The reference expands these through a color-key conversion: a sample is
            // transparent when its 8-bit value equals the low byte of the key.
            var out = [UInt8](repeating: 255, count: n * 4)
            var key = -1
            if case .gray(let g)? = image.transparency {
                key = image.mode == "1" ? (g != 0 ? 255 : 0) : g & 0xFF
            }
            let wide = image.samples16 ?? []
            for i in 0..<n {
                let v: UInt8
                if image.mode == "1" {
                    v = image.pixels[i] != 0 ? 255 : 0
                } else {
                    v = i < wide.count ? (wide[i] > 255 ? 255 : UInt8(wide[i])) : 0
                }
                out[i * 4] = v
                out[i * 4 + 1] = v
                out[i * 4 + 2] = v
                if Int(v) == key { out[i * 4 + 3] = 0 }
            }
            rgba = Raster(width: w, height: h, channels: 4, pixels: out)
            notes.append("converted \(image.mode) to RGBA")
        default:
            rgba = image.rgba()
            notes.append("converted \(image.mode) to RGBA")
        }
        return (index, rgba, notes)
    }

    // MARK: - BMP

    @inline(__always)
    private static func i32le(_ data: [UInt8], _ i: Int) -> Int {
        Int(Int32(truncatingIfNeeded: data.u32le(i)))
    }

    /// Rows of pixel data a BMP holds past its declared height, or nil.
    ///
    /// Rows come back top row first. A run of zero bytes is not counted.
    public static func bmpHiddenRows(_ data: [UInt8], maxPixels: Int) -> BMPHiddenRows? {
        if data.count < 54 || data[0] != 0x42 || data[1] != 0x4D { return nil }
        let offset = data.u32le(10)
        if data.u32le(14) < 40 { return nil }
        let width = i32le(data, 18)
        var height = i32le(data, 22)
        let bpp = data.u16le(28)
        let compression = data.u32le(30)
        let topDown = height < 0
        height = abs(height)
        if width <= 0 || height <= 0 { return nil }
        if ![1, 4, 8, 16, 24, 32].contains(bpp) || !(compression == 0 || compression == 3) { return nil }
        if offset < 54 || offset >= data.count { return nil }
        let row = ((width * bpp + 31) / 32) * 4
        let rows = (data.count - offset) / row
        let extra = rows - height
        if extra < 1 || area(width, rows) > maxPixels { return nil }
        var any = false
        data.withUnsafeBufferPointer { buf in
            var i = offset + height * row
            let end = offset + rows * row
            while i < end {
                if buf[i] != 0 {
                    any = true
                    break
                }
                i += 1
            }
        }
        if !any { return nil }
        if !(bpp == 24 || bpp == 32) || compression != 0 {
            return BMPHiddenRows(width: width, height: height, extra: extra, hidden: nil, full: nil)
        }
        let step = bpp / 8
        var rgb = [UInt8](repeating: 0, count: rows * width * 3)
        data.withUnsafeBufferPointer { src in
            rgb.withUnsafeMutableBufferPointer { dst in
                for y in 0..<rows {
                    // File rows run bottom to top unless the height is negative, so the rows
                    // past the declared count sit above the picture.
                    let fileRow = topDown ? y : rows - 1 - y
                    var s = offset + fileRow * row
                    var d = y * width * 3
                    for _ in 0..<width {
                        dst[d] = src[s + 2]
                        dst[d + 1] = src[s + 1]
                        dst[d + 2] = src[s]
                        s += step
                        d += 3
                    }
                }
            }
        }
        let full = Raster(width: width, height: rows, channels: 3, pixels: rgb)
        let hidden =
            topDown
            ? full.cropped(x0: 0, y0: height, x1: width, y1: rows)
            : full.cropped(x0: 0, y0: 0, x1: width, y1: extra)
        return BMPHiddenRows(width: width, height: height, extra: extra, hidden: hidden, full: full)
    }
}

// MARK: - PNG decode, the reference decoder's way

extension HuntImage {
    /// A PNG opened the way the reference decoder opens it.
    struct OpenedPNG {
        var image: DecodedImage
        /// eXIf payload, the last one read.
        var exif: [UInt8]?
        /// Failure that only shows when a paletted image is expanded to RGBA.
        var convertError: String?
    }

    private enum KeyColor {
        case none
        case index(Int)
        case alphas([UInt8])
        case gray(Int)
        case rgb(Int, Int, Int)
    }

    /// What the chunk reader knows so far. A later IHDR replaces the size even when its
    /// color type is not one the decoder knows.
    private struct StreamState {
        var width = 0
        var height = 0
        var mode = ""
        var depth = 0
        var color = 0
        var interlaced = false
        var palette: [UInt8]?
        var key = KeyColor.none
        var exif: [UInt8]?
    }

    private static let tagDDAT = tag("D", "D", "A", "T")
    private static let tagICCP = tag("i", "C", "C", "P")
    private static let tagZTXT = tag("z", "T", "X", "t")
    private static let feedSize = 65536
    private static let bombLimit: UInt64 = 2 * (1024 * 1024 * 1024 / 4 / 3)

    @inline(__always)
    private static func tagAt(_ data: [UInt8], _ i: Int) -> UInt32 {
        UInt32(truncatingIfNeeded: data.u32be(i))
    }

    /// Four bytes of letters, digits, or underscore.
    private static func isChunkID(_ data: [UInt8], _ at: Int) -> Bool {
        if at + 4 > data.count { return false }
        for i in at..<at + 4 {
            let b = data[i]
            let ok = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F
            if !ok { return false }
        }
        return true
    }

    /// Python `repr(bytes)`.
    static func pyBytesRepr(_ bytes: ArraySlice<UInt8>) -> String {
        let quote: UInt8 = bytes.contains(0x27) && !bytes.contains(0x22) ? 0x22 : 0x27
        var out = "b" + String(UnicodeScalar(quote))
        let hex = Array("0123456789abcdef")
        for b in bytes {
            switch b {
            case 0x5C: out += "\\\\"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case quote: out += "\\" + String(UnicodeScalar(quote))
            case 0x20...0x7E: out.unicodeScalars.append(UnicodeScalar(b))
            default:
                out += "\\x"
                out.append(hex[Int(b >> 4)])
                out.append(hex[Int(b & 15)])
            }
        }
        return out + String(UnicodeScalar(quote))
    }

    /// Take `length` bytes of a chunk body, or fail the way a short read does.
    private static func chunkBody(_ data: [UInt8], _ pos: inout Int, _ length: Int) throws -> Range<Int> {
        if length <= 0 { return pos..<pos }
        if data.count - pos < length {
            pos = data.count
            throw ImageDecodeError("Truncated File Read")
        }
        let body = pos..<pos + length
        pos += length
        return body
    }

    /// Read an IHDR body. False when its filter method is not zero.
    private static func readHeader(_ data: [UInt8], _ body: Range<Int>, _ st: inout StreamState) throws -> Bool {
        if body.count < 13 { throw ImageDecodeError("Truncated IHDR chunk") }
        let s = body.lowerBound
        st.width = data.u32be(s)
        st.height = data.u32be(s + 4)
        let depth = Int(data[s + 8])
        let color = Int(data[s + 9])
        if let layout = PNG.layout(bitDepth: depth, colorType: color) {
            st.mode = layout.mode
            st.depth = depth
            st.color = color
        }
        if data[s + 12] != 0 { st.interlaced = true }
        return data[s + 11] == 0
    }

    /// Read a tRNS body for the mode the stream is in.
    private static func readKey(_ data: [UInt8], _ body: Range<Int>, _ st: inout StreamState) throws {
        let s = body.lowerBound
        switch st.mode {
        case "P":
            // One fully transparent entry among opaque ones is kept as its index. Like the
            // reference pattern, a final newline byte does not count.
            var scan = body
            if let lastByte = scan.last, data[lastByte] == 0x0A, scan.count > 1 { scan = scan.lowerBound..<lastByte }
            func simple(_ r: Range<Int>) -> Int? {
                var zero: Int?
                for i in r {
                    if data[i] == 0 {
                        if zero != nil { return nil }
                        zero = i - s
                    } else if data[i] != 0xFF {
                        return nil
                    }
                }
                return zero
            }
            if let i = simple(body) ?? simple(scan) {
                st.key = .index(i)
            } else {
                st.key = .alphas(Array(data[body]))
            }
        case "1", "L", "I;16":
            if body.count < 2 { throw ImageDecodeError("Truncated tRNS chunk") }
            let v = data.u16be(s)
            st.key = .gray(st.mode == "1" ? (v != 0 ? 255 : 0) : v)
        case "RGB":
            if body.count < 6 { throw ImageDecodeError("Truncated tRNS chunk") }
            st.key = .rgb(data.u16be(s), data.u16be(s + 2), data.u16be(s + 4))
        default:
            break
        }
    }

    /// An fdAT chunk outside an animation never gets as far as its data.
    private static func frameDataFailure(_ data: [UInt8], _ pos: Int, _ length: Int) -> ImageDecodeError {
        if length < 4 { return ImageDecodeError("APNG contains truncated fDAT chunk") }
        if data.count - pos < 4 { return ImageDecodeError("Truncated File Read") }
        return ImageDecodeError("APNG contains frame sequence errors")
    }

    private static let shortChunks: [(tag: UInt32, least: Int, message: String)] = [
        (tag("g", "A", "M", "A"), 4, "Truncated gAMA chunk"),
        (tag("c", "H", "R", "M"), 32, "Truncated cHRM chunk"),
        (tag("s", "R", "G", "B"), 1, "Truncated sRGB chunk"),
        (tag("p", "H", "Y", "s"), 9, "Truncated pHYs chunk"),
        (tagACTL, 8, "APNG contains truncated acTL chunk"),
        (tagFCTL, 26, "APNG contains truncated fcTL chunk"),
    ]

    /// Failure of an ancillary chunk whose body is too short for its type.
    private static func shortChunkFailure(_ cid: UInt32, _ length: Int) -> ImageDecodeError? {
        for entry in shortChunks where entry.tag == cid && length < entry.least {
            return ImageDecodeError(entry.message)
        }
        return nil
    }

    /// Failure of a well-sized ancillary chunk that is read after the pixel data, where
    /// no checksum stands between its content and the reader.
    private static func lateChunkFailure(
        _ data: [UInt8], _ cid: UInt32, _ body: Range<Int>, _ st: StreamState
    ) -> ImageDecodeError? {
        let s = body.lowerBound
        switch cid {
        case tagFCTL:
            if data.u32be(s) != 0 { return ImageDecodeError("APNG contains frame sequence errors") }
            let (w, h) = (data.u32be(s + 4), data.u32be(s + 8))
            let (x, y) = (data.u32be(s + 12), data.u32be(s + 16))
            if x + w > st.width || y + h > st.height { return ImageDecodeError("APNG contains invalid frames") }
        case tagICCP, tagZTXT:
            // The method byte follows the first NUL of the name.
            var i = body.upperBound
            for k in body where data[k] == 0 {
                i = k
                break
            }
            if cid == tagICCP {
                let at = i == body.upperBound ? s : i + 1
                if at >= body.upperBound { return ImageDecodeError("index out of range") }
                if data[at] != 0 {
                    return ImageDecodeError("Unknown compression method \(data[at]) in iCCP chunk")
                }
            } else if i + 1 < body.upperBound, data[i + 1] != 0 {
                return ImageDecodeError("Unknown compression method \(data[i + 1]) in zTXt chunk")
            }
        default:
            break
        }
        return nil
    }

    /// Decode a PNG with the reference decoder's rules for damaged files.
    ///
    /// Header chunks are read up to the first IDAT. The image stream is then fed in the
    /// same pieces, one row at a time: a stream that ends cleanly on a row boundary leaves
    /// the rows after it black, a damaged one fails even when the damage sits right after
    /// the last row, and a stream that just stops is a truncated file. Chunks after the
    /// pixel data are still read, so a cut chunk there fails the load as well.
    static func openPNG(_ data: [UInt8]) throws -> OpenedPNG {
        let n = data.count
        let unidentified = ImageDecodeError("cannot identify image file")
        guard data.starts(withBytes: pngMagic) else { throw unidentified }
        var st = StreamState()
        var pos = 8
        var remaining = -1
        while true {
            if n - pos < 8 || !isChunkID(data, pos + 4) { throw unidentified }
            let length = data.u32be(pos)
            let cid = tagAt(data, pos + 4)
            pos += 8
            if cid == tagIDAT {
                remaining = length
                break
            }
            if cid == tagIEND { break }
            if cid == tagFDAT {
                let failure = frameDataFailure(data, pos, length)
                throw length < 4 || n - pos < 4 ? failure : unidentified
            }
            let body = try chunkBody(data, &pos, length)
            if let failure = shortChunkFailure(cid, length) { throw failure }
            switch cid {
            case tagIHDR:
                if !(try readHeader(data, body, &st)) { throw unidentified }
            case tagPLTE:
                if st.mode == "P" { st.palette = Array(data[body]) }
            case tagTRNS:
                try readKey(data, body, &st)
            case tagEXIF:
                st.exif = Array(data[body])
            default:
                break
            }
            if n - pos < 4 { throw unidentified }
            if CRC32.checksum(data[(body.lowerBound - 4)..<body.upperBound]) != tagAt(data, pos) { throw unidentified }
            pos += 4
        }
        if st.mode.isEmpty || st.width <= 0 || st.height <= 0 { throw unidentified }
        let pixels = UInt64(st.width) * UInt64(st.height)
        if pixels > bombLimit {
            throw ImageDecodeError(
                "Image size (\(pixels) pixels) exceeds limit of \(bombLimit) pixels, could be decompression bomb DOS attack.")
        }
        if remaining < 0 { throw ImageDecodeError("cannot load this image") }
        if st.mode == "P", let palette = st.palette, palette.count * 8 / 24 > 256 {
            throw ImageDecodeError("invalid palette size")
        }

        let header = PNG.Header(
            width: st.width, height: st.height, bitDepth: st.depth, colorType: st.color,
            interlace: st.interlaced ? 1 : 0)
        let mode = st.mode
        let palette = st.palette
        let (bitsPerPixel, passes, rawSize) = PNG.passes(header)
        var raw = [UInt8](repeating: 0, count: rawSize)
        // A decoder error is raised only after the chunks behind the pixel data are read.
        var failure: String?
        let stream = ZlibStream()
        var passIndex = 0
        var rowInPass = 0
        var rowStart = 0
        var filled = 0
        var rowEnd = 1 + (passes[0].w * bitsPerPixel + 7) / 8

        try data.withUnsafeBufferPointer { srcBuf in
            try raw.withUnsafeMutableBufferPointer { dstBuf in
                let src = srcBuf.baseAddress!
                let dst = dstBuf.baseAddress!
                decode: while true {
                    while remaining == 0 {
                        pos = min(n, pos + 4)
                        if n - pos < 4 { throw ImageDecodeError("image file is truncated") }
                        if n - pos < 8 || !isChunkID(data, pos + 4) {
                            let cid = pyBytesRepr(data[(pos + 4)..<min(n, pos + 8)])
                            throw ImageDecodeError("broken PNG file (chunk \(cid))")
                        }
                        let length = data.u32be(pos)
                        let cid = tagAt(data, pos + 4)
                        if cid != tagIDAT && cid != tagDDAT && cid != tagFDAT {
                            throw ImageDecodeError("image file is truncated (0 bytes not processed)")
                        }
                        pos += 8
                        if cid == tagFDAT { throw frameDataFailure(data, pos, length) }
                        remaining = length
                    }
                    let want = min(feedSize, remaining)
                    remaining -= want
                    let got = min(want, n - pos)
                    if got == 0 { throw ImageDecodeError("image file is truncated (0 bytes not processed)") }
                    var ip = pos
                    let feedEnd = pos + got
                    pos = feedEnd
                    while ip < feedEnd {
                        var op = rowStart + filled
                        let status = stream.run(src, &ip, feedEnd, dst, &op, rowEnd)
                        if status == .dataError {
                            failure = "broken data stream when reading image file"
                            break decode
                        }
                        if op < rowEnd {
                            // The rest of this piece is dropped, as the reference does when a stream ends mid-row.
                            filled = op - rowStart
                            break
                        }
                        if dst[rowStart] > 4 {
                            failure = "unrecognized data stream contents when reading image file"
                            break decode
                        }
                        filled = 0
                        rowStart = rowEnd
                        rowInPass += 1
                        if rowInPass >= passes[passIndex].h {
                            passIndex += 1
                            rowInPass = 0
                        }
                        if passIndex >= passes.count || status == .streamEnd { break decode }
                        rowEnd = rowStart + 1 + (passes[passIndex].w * bitsPerPixel + 7) / 8
                    }
                }
            }
        }

        // Chunks after the pixel data.
        pos = min(n, pos + remaining)
        while true {
            pos = min(n, pos + 4)
            if n - pos < 8 || !isChunkID(data, pos + 4) { break }
            let length = data.u32be(pos)
            let cid = tagAt(data, pos + 4)
            pos += 8
            if cid == tagIEND { break }
            if cid == tagFDAT { throw frameDataFailure(data, pos, length) }
            let body = try chunkBody(data, &pos, length)
            if let failure = shortChunkFailure(cid, length) ?? lateChunkFailure(data, cid, body, st) { throw failure }
            switch cid {
            case tagIHDR:
                if !(try readHeader(data, body, &st)) { throw ImageDecodeError("unknown filter category") }
            case tagTRNS:
                try readKey(data, body, &st)
            case tagEXIF:
                st.exif = Array(data[body])
            default:
                break
            }
        }
        if let failure { throw ImageDecodeError(failure) }

        var image = try PNG.unpack(header: header, mode: mode, raw: &raw, palette: palette, transparency: nil)
        var convertError: String?
        switch (mode, st.key) {
        case ("P", .index(let i)):
            if i >= 256 {
                convertError = "palette index out of range"
            } else {
                image.transparency = .palette([UInt8](repeating: 255, count: i) + [0])
            }
        case ("P", .alphas(let alphas)):
            if alphas.count > 256 {
                convertError = "palette index out of range"
            } else {
                image.transparency = .palette(alphas)
            }
        case ("P", .gray), ("P", .rgb):
            convertError = "Transparency for P mode should be bytes or int"
        case ("1", .gray(let g)), ("L", .gray(let g)), ("I;16", .gray(let g)):
            image.transparency = .gray(g)
        case ("RGB", .rgb(let r, let g, let b)):
            image.transparency = .rgb(r, g, b)
        default:
            break
        }
        return OpenedPNG(image: image, exif: st.exif, convertError: convertError)
    }

    // MARK: - Orientation

    /// EXIF orientation of an eXIf payload, 1 when it has none that turns the image.
    ///
    /// The first IFD is read the way the reference library reads it. The first stored
    /// entry with tag 0x0112 counts, whatever its type: the first value of an integer
    /// list, a float that is a whole number, or a rational that reduces to one. Text and
    /// byte values never turn the image. Reading stops at the first entry or value that
    /// runs past the end of the payload, and entries before it still count.
    static func exifOrientation(_ exif: [UInt8]) throws -> Int {
        var start = 0
        if exif.hasBytes([0x45, 0x78, 0x69, 0x66, 0, 0], at: 0) { start = 6 }
        let end = exif.count
        let n = end - start
        if n <= 0 { return 1 }
        let head = exif[start..<start + min(8, n)]
        let prefixes: [[UInt8]] = [
            [0x4D, 0x4D, 0, 0x2A], [0x49, 0x49, 0x2A, 0], [0x4D, 0x4D, 0x2A, 0], [0x49, 0x49, 0, 0x2A],
            [0x4D, 0x4D, 0, 0x2B], [0x49, 0x49, 0x2B, 0],
        ]
        guard n >= 4, prefixes.contains(Array(head.prefix(4))) else {
            throw ImageDecodeError("not a TIFF file (header \(pyBytesRepr(head)) not valid)")
        }
        // Only the little-endian BigTIFF mark is taken as BigTIFF, and its 8-byte offset
        // lies outside the header that is handed over.
        if exif[start + 2] == 43 { throw ImageDecodeError("unpack requires a buffer of 8 bytes") }
        if n < 8 { throw ImageDecodeError("unpack requires a buffer of 4 bytes") }
        let big = exif[start] == 0x4D
        func u16(_ i: Int) -> Int {
            big ? Int(exif[i]) << 8 | Int(exif[i + 1]) : Int(exif[i + 1]) << 8 | Int(exif[i])
        }
        func u32(_ i: Int) -> Int {
            big ? u16(i) << 16 | u16(i + 2) : u16(i + 2) << 16 | u16(i)
        }
        func signed(_ v: Int, _ bits: Int) -> Int {
            v >= 1 << (bits - 1) ? v - 1 << bits : v
        }
        var p = start + u32(start + 4)
        if end - p < 2 { return 1 }
        let count = u16(p)
        p += 2
        var outOfLine = 0
        var stored = Set<Int>()
        for _ in 0..<count {
            if end - p < 12 { return 1 }
            let tagID = u16(p)
            let type = u16(p + 2)
            let values = u32(p + 4)
            var at = p + 8
            p += 12
            if stored.contains(tagID) { continue }
            let unit: Int
            switch type {
            case 1, 2, 6, 7: unit = 1
            case 3, 8: unit = 2
            case 4, 9, 11, 13: unit = 4
            case 5, 10, 12, 16: unit = 8
            default: continue
            }
            let size = values * unit
            if size > 4 {
                outOfLine += size
                if outOfLine > n { continue }
                at = start + u32(at)
                if end - at < size { return 1 }
            }
            if size == 0 { continue }
            if tagID != 0x0112 {
                stored.insert(tagID)
                continue
            }
            switch type {
            case 3: return u16(at)
            case 4, 13: return u32(at)
            case 6: return signed(Int(exif[at]), 8)
            case 8: return signed(u16(at), 16)
            case 9: return signed(u32(at), 32)
            case 16:
                let lo = big ? u32(at + 4) : u32(at)
                let hi = big ? u32(at) : u32(at + 4)
                return hi == 0 ? lo : 1
            case 11:
                let v = Float(bitPattern: UInt32(u32(at)))
                for k in 2...8 where v == Float(k) { return k }
                return 1
            case 12:
                let lo = UInt64(big ? u32(at + 4) : u32(at))
                let hi = UInt64(big ? u32(at) : u32(at + 4))
                let v = Double(bitPattern: hi << 32 | lo)
                for k in 2...8 where v == Double(k) { return k }
                return 1
            case 5, 10:
                var num = u32(at)
                var den = u32(at + 4)
                if type == 10 {
                    num = signed(num, 32)
                    den = signed(den, 32)
                }
                if den == 0 { return 1 }
                for k in 2...8 where num == k * den { return k }
                return 1
            default:
                return 1
            }
        }
        return 1
    }

    /// Pillow `transpose` for an EXIF orientation of 2 through 8. Other values return the image unchanged.
    static func transposed(_ image: DecodedImage, orientation: Int) -> DecodedImage {
        guard orientation >= 2 && orientation <= 8 else { return image }
        let w = image.width
        let h = image.height
        let swap = orientation >= 5
        let ow = swap ? h : w
        let oh = swap ? w : h
        // Source (x, y) of the output pixel (X, Y).
        @inline(__always) func source(_ X: Int, _ Y: Int) -> Int {
            let x: Int
            let y: Int
            switch orientation {
            case 2: (x, y) = (w - 1 - X, Y)
            case 3: (x, y) = (w - 1 - X, h - 1 - Y)
            case 4: (x, y) = (X, h - 1 - Y)
            case 5: (x, y) = (Y, X)
            case 6: (x, y) = (Y, h - 1 - X)
            case 7: (x, y) = (w - 1 - Y, h - 1 - X)
            default: (x, y) = (w - 1 - Y, X)
            }
            return y * w + x
        }
        var out = image
        out.width = ow
        out.height = oh
        let c = image.channels
        if image.pixels.count == w * h * c {
            var pixels = [UInt8](repeating: 0, count: image.pixels.count)
            image.pixels.withUnsafeBufferPointer { src in
                pixels.withUnsafeMutableBufferPointer { dst in
                    var d = 0
                    for Y in 0..<oh {
                        for X in 0..<ow {
                            let s = source(X, Y) * c
                            for k in 0..<c { dst[d + k] = src[s + k] }
                            d += c
                        }
                    }
                }
            }
            out.pixels = pixels
        }
        if let wide = image.samples16, wide.count == w * h {
            var samples = [UInt16](repeating: 0, count: wide.count)
            var d = 0
            for Y in 0..<oh {
                for X in 0..<ow {
                    samples[d] = wide[source(X, Y)]
                    d += 1
                }
            }
            out.samples16 = samples
        }
        return out
    }
}
