/// Quantized DCT coefficients of a JPEG, laid out as `jpeglib.read_dct` returns them.
public struct JPEGCoefficients: Sendable {
    public struct Component: Sendable {
        public var blocksWide: Int
        public var blocksHigh: Int
        /// `blocks[(by * blocksWide + bx) * 64 + k]`, with `k` in row-major order
        /// inside the block.
        public var blocks: [Int16]
        /// The component's quantization table in row-major order.
        public var quantTable: [UInt16]

        public init(blocksWide: Int, blocksHigh: Int, blocks: [Int16], quantTable: [UInt16]) {
            self.blocksWide = blocksWide
            self.blocksHigh = blocksHigh
            self.blocks = blocks
            self.quantTable = quantTable
        }
    }

    /// Y first, then Cb and Cr when present.
    public var components: [Component]
    public var width: Int
    public var height: Int

    public init(components: [Component], width: Int, height: Int) {
        self.components = components
        self.width = width
        self.height = height
    }
}

/// Baseline and progressive JPEG reader, matched to libjpeg-turbo output.
public enum JPEGCodec {
    /// Pillow refuses to open anything larger than twice its `MAX_IMAGE_PIXELS`.
    private static let pillowPixelLimit = 2 * 89_478_485

    /// Pillow `Image.open(BytesIO(data))` then `.load()`: mode "L", "RGB", or "CMYK", format "JPEG".
    /// No EXIF orientation is applied. Throws `ImageDecodeError` where Pillow raises.
    public static func decodeImage(_ data: [UInt8], maxPixels: Int? = nil) throws -> DecodedImage {
        let info = try open(data, maxPixels: maxPixels)
        let decoder = JPEGDecoder(data, feed: .stepped(65536))
        do {
            try decoder.readHeader()
            try decoder.start(denominator: 1, grayOutput: false, coefficientsOnly: false)
            guard decoder.imageWidth == info.width, decoder.imageHeight == info.height else {
                throw JPEGFault.broken
            }
            try decoder.decodePlanes()
            try decoder.finish()
        } catch let fault as JPEGFault {
            throw error(fault)
        }
        let (pixels, channels) = decoder.render(.native)
        return DecodedImage(
            format: "JPEG", mode: info.mode, width: decoder.outputWidth, height: decoder.outputHeight,
            channels: channels, pixels: pixels)
    }

    /// Quantized DCT coefficients, as `jpeglib.read_dct(path)` returns them.
    public static func readDCT(_ data: [UInt8]) throws -> JPEGCoefficients {
        let decoder = JPEGDecoder(data, feed: .whole)
        do {
            try decoder.readHeader()
            try decoder.start(denominator: 1, grayOutput: false, coefficientsOnly: true)
            try decoder.decodeScans(nil)
        } catch let fault as JPEGFault {
            throw error(fault)
        }
        var components: [JPEGCoefficients.Component] = []
        for component in decoder.components {
            let wide = component.widthInBlocks
            let high = component.heightInBlocks
            var blocks = [Int16](repeating: 0, count: wide * high * 64)
            if let source = component.coefficients {
                blocks.withUnsafeMutableBufferPointer { buffer in
                    for row in 0..<high {
                        (buffer.baseAddress! + row * wide * 64).update(
                            from: source + row * component.blocksPerRow * 64, count: wide * 64)
                    }
                }
            }
            let slot = component.quantIndex
            let table = slot < 4 ? decoder.quantTables[slot] : nil
            components.append(
                JPEGCoefficients.Component(
                    blocksWide: wide, blocksHigh: high, blocks: blocks,
                    quantTable: table ?? [UInt16](repeating: 0, count: 64)))
        }
        return JPEGCoefficients(components: components, width: decoder.imageWidth, height: decoder.imageHeight)
    }

    /// `veilscan.image_io.jpeg_roundtrip(rgb, quality)`: `cv2.imencode(".jpg", ..., quality)` then
    /// `cv2.imdecode`. Bit-exact. The result always has three channels; a gray raster is
    /// read as R = G = B and channels past the third are ignored.
    public static func roundtrip(_ rgb: Raster, quality: Int) -> Raster {
        JPEGRoundTrip.run(rgb, quality: quality)
    }

    /// Pillow `im.draft("L", (max(1, w // denominator), max(1, h // denominator))); im.convert("L")`:
    /// DCT-domain scaled gray decode. A picture narrower or shorter than the denominator
    /// gets the smaller scale Pillow picks for it.
    public static func decodeScaledGray(_ data: [UInt8], denominator: Int) throws -> Raster {
        let info = try open(data, maxPixels: nil)
        // `draft` compares the picture with the requested size and settles on the largest
        // of 8, 4, 2, 1 that does not exceed the smaller ratio.
        let step = max(1, denominator)
        let ratio = min(info.width / max(1, info.width / step), info.height / max(1, info.height / step))
        let scale = ratio >= 8 ? 8 : (ratio >= 4 ? 4 : (ratio >= 2 ? 2 : 1))
        let decoder = JPEGDecoder(data, feed: .stepped(65536))
        do {
            try decoder.readHeader()
            try decoder.start(denominator: scale, grayOutput: info.mode != "CMYK", coefficientsOnly: false)
            guard decoder.imageWidth == info.width, decoder.imageHeight == info.height else {
                throw JPEGFault.broken
            }
            try decoder.decodePlanes()
            try decoder.finish()
        } catch let fault as JPEGFault {
            throw error(fault)
        }
        let (pixels, channels) = decoder.render(info.mode == "CMYK" ? .native : .gray)
        let width = decoder.outputWidth
        let height = decoder.outputHeight
        if channels == 1 {
            return Raster(width: width, height: height, channels: 1, pixels: pixels)
        }
        // `draft` leaves a CMYK file in CMYK; `convert("L")` then goes through RGB.
        var gray = [UInt8](repeating: 0, count: width * height)
        for i in 0..<width * height {
            let k = 255 - Int(pixels[4 * i + 3])
            let r = pillowInk(Int(pixels[4 * i]), k)
            let g = pillowInk(Int(pixels[4 * i + 1]), k)
            let b = pillowInk(Int(pixels[4 * i + 2]), k)
            gray[i] = UInt8((r * 19595 + g * 38470 + b * 7471 + 0x8000) >> 16)
        }
        return Raster(width: width, height: height, channels: 1, pixels: gray)
    }

    /// One channel of Pillow's CMYK to RGB: `nk - MULDIV255(ink, nk)`, clipped.
    private static func pillowInk(_ ink: Int, _ nk: Int) -> Int {
        var t = ink * nk + 128
        t = ((t >> 8) + t) >> 8
        return min(max(nk - t, 0), 255)
    }

    // MARK: Shared

    private static func open(_ data: [UInt8], maxPixels: Int?) throws -> JPEGOpenInfo {
        let info = try JPEGOpenInfo.read(data)
        let pixels = info.width * info.height
        if let cap = maxPixels, pixels > cap {
            throw ImageDecodeError("image size \(info.width)x\(info.height) is over the pixel limit")
        }
        if pixels > pillowPixelLimit {
            throw ImageDecodeError(
                "Image size (\(pixels) pixels) exceeds limit of \(pillowPixelLimit) pixels, "
                    + "could be decompression bomb DOS attack.")
        }
        guard info.hasScan else { throw ImageDecodeError("cannot load this image") }
        return info
    }

    private static func error(_ fault: JPEGFault) -> ImageDecodeError {
        switch fault {
        case .broken:
            return ImageDecodeError("broken data stream when reading image file")
        case .truncated(let unprocessed):
            return ImageDecodeError("image file is truncated (\(unprocessed) bytes not processed)")
        case .unsupported(let message):
            return ImageDecodeError(message)
        }
    }
}
