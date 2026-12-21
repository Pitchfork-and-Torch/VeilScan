/// Still-image decoding by file signature.
public enum ImageCodec {
    /// Pillow's format name for the file signature: "PNG", "JPEG", "BMP", "GIF", "TIFF", "WEBP".
    /// Nil when the signature is not an image this module reads.
    public static func sniffFormat(_ data: [UInt8]) -> String? {
        if PNG.isPNG(data) { return "PNG" }
        if data.starts(withBytes: [0xFF, 0xD8, 0xFF]) { return "JPEG" }
        if GIF.isGIF(data) { return "GIF" }
        if BMP.isBMP(data) { return "BMP" }
        if TIFF.isTIFF(data) { return "TIFF" }
        if WebP.isWebP(data) { return "WEBP" }
        return nil
    }

    /// Decode the first frame as Pillow `Image.open(...)` followed by `.load()` gives it.
    ///
    /// Failures carry Pillow's message where Pillow has a fixed one ("image file is truncated (6 bytes
    /// not processed)", "Unsupported BMP compression (4)", the decompression bomb text), because the
    /// reference engine prints it. `maxPixels` refuses a larger declared canvas before any pixel is
    /// read. Falls back to `Platform.hooks.decodeImage` for what this module cannot read.
    public static func decode(_ data: [UInt8], maxPixels: Int? = nil) throws -> DecodedImage {
        switch sniffFormat(data) {
        case "PNG":
            return try APNG.decodeFirst(data, maxPixels: maxPixels)
        case "JPEG":
            if let size = jpegFrameSize(data) {
                try PillowLimits.bombCheck(width: size.width, height: size.height)
            }
            return try JPEGCodec.decodeImage(data, maxPixels: maxPixels)
        case "BMP":
            return try BMP.decode(data, maxPixels: maxPixels)
        case "GIF":
            return try GIF.decode(data, maxPixels: maxPixels)
        case "TIFF":
            return try TIFF.decode(data, maxPixels: maxPixels)
        case "WEBP":
            return try WebP.decode(data, maxPixels: maxPixels)
        default:
            if let image = Platform.hooks.decodeImage?(data) { return image }
            throw ImageDecodeError("cannot identify image file")
        }
    }

    /// Declared pixel size from the header alone, without decoding. Nil when unknown.
    ///
    /// Port of `veilscan.hunt.image.declared_size`: the PNG IHDR and the JPEG frame header are read
    /// directly, everything else reports the size Pillow has after `Image.open`, which is nil when
    /// Pillow refuses the file (a broken header, or a canvas over the decompression bomb limit).
    public static func declaredSize(_ data: [UInt8]) -> (width: Int, height: Int)? {
        if PNG.isPNG(data), data.count >= 24, data.hasBytes(Array("IHDR".utf8), at: 12) {
            return (data.u32be(16), data.u32be(20))
        }
        if let size = jpegFrameSize(data) { return size }
        let size: (width: Int, height: Int)?
        switch sniffFormat(data) {
        case "PNG": size = pngOpenSize(data)
        case "JPEG": size = jpegOpenSize(data)
        case "BMP": size = BMP.declaredSize(data)
        case "GIF": size = GIF.declaredSize(data)
        case "TIFF": size = TIFF.declaredSize(data)
        case "WEBP": size = WebP.declaredSize(data)
        default: size = nil
        }
        guard let size, size.width > 0, size.height > 0 else { return nil }
        if PillowLimits.bombMessage(width: size.width, height: size.height) != nil { return nil }
        return size
    }

    /// Port of `veilscan.hunt.image.jpeg_frame`, size only: the first SOF0, SOF1 or SOF2 before the scan.
    static func jpegFrameSize(_ data: [UInt8]) -> (width: Int, height: Int)? {
        guard data.starts(withBytes: [0xFF, 0xD8]) else { return nil }
        var i = 2
        let n = data.count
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
            if marker == 0x00 || marker == 0x01 || marker == 0xD8 || (0xD0...0xD7).contains(marker) {
                i += 2
                continue
            }
            if marker == 0xD9 { break }
            let seglen = data.u16be(i + 2)
            if seglen < 2 { break }
            if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2) && seglen >= 8 && i + 9 <= n {
                return (data.u16be(i + 7), data.u16be(i + 5))
            }
            if marker == 0xDA { break }
            i += 2 + seglen
        }
        return nil
    }

    /// Size Pillow's JPEG plugin reports for a file `jpegFrameSize` does not cover: any other SOF marker.
    private static func jpegOpenSize(_ data: [UInt8]) -> (width: Int, height: Int)? {
        var i = 2
        let n = data.count
        while i + 4 <= n {
            guard data[i] == 0xFF else { return nil }
            let marker = data[i + 1]
            if marker == 0xFF {
                i += 1
                continue
            }
            if marker == 0xD9 || marker == 0xDA { return nil }
            let seglen = data.u16be(i + 2)
            if seglen < 2 { return nil }
            let sof = (0xC0...0xCF).contains(marker) && marker != 0xC4 && marker != 0xC8 && marker != 0xCC
            if sof && seglen >= 8 && i + 9 <= n { return (data.u16be(i + 7), data.u16be(i + 5)) }
            i += 2 + seglen
        }
        return nil
    }

    /// Size Pillow's PNG plugin reports when IHDR is not the first chunk: the IHDR it meets before IDAT.
    private static func pngOpenSize(_ data: [UInt8]) -> (width: Int, height: Int)? {
        var size: (width: Int, height: Int)?
        for chunk in PNG.chunks(data) {
            if !chunk.complete { return nil }
            if chunk.type == "IDAT" { break }
            if !chunk.crcOK { return nil }
            if chunk.type == "IHDR" {
                guard chunk.length >= 13 else { return nil }
                size = (data.u32be(chunk.dataStart), data.u32be(chunk.dataStart + 4))
            }
        }
        return size
    }
}
