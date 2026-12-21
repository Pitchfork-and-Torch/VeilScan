/// Interleaved 8-bit pixels, row-major. `channels` is 1 (gray), 3 (RGB), or 4 (RGBA).
public struct Raster: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var channels: Int
    public var pixels: [UInt8]

    public init(width: Int, height: Int, channels: Int, pixels: [UInt8]) {
        precondition(pixels.count == width * height * channels, "raster size mismatch")
        self.width = width
        self.height = height
        self.channels = channels
        self.pixels = pixels
    }

    public init(width: Int, height: Int, channels: Int, fill: UInt8 = 0) {
        self.init(
            width: width, height: height, channels: channels,
            pixels: [UInt8](repeating: fill, count: width * height * channels))
    }

    @inlinable
    public func index(_ x: Int, _ y: Int, _ c: Int = 0) -> Int {
        (y * width + x) * channels + c
    }

    /// One channel as its own plane.
    public func plane(_ c: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * height)
        var src = c
        for i in 0..<out.count {
            out[i] = pixels[src]
            src += channels
        }
        return out
    }

    /// Rows `y0..<y1`, columns `x0..<x1`.
    public func cropped(x0: Int, y0: Int, x1: Int, y1: Int) -> Raster {
        let w = max(0, x1 - x0)
        let h = max(0, y1 - y0)
        var out = [UInt8]()
        out.reserveCapacity(w * h * channels)
        for y in y0..<y0 + h {
            let start = (y * width + x0) * channels
            out.append(contentsOf: pixels[start..<start + w * channels])
        }
        return Raster(width: w, height: h, channels: channels, pixels: out)
    }
}

/// A decoded still image in its native sample layout, described the way Pillow does.
///
/// `mode` carries Pillow's mode name, because the reference engine branches on it:
/// "1", "L", "LA", "P", "RGB", "RGBA", "I;16", "CMYK".
public struct DecodedImage: Sendable {
    public enum Transparency: Equatable, Sendable {
        /// tRNS of a palette image: one alpha byte per palette entry, possibly short.
        case palette([UInt8])
        /// tRNS of a gray image: the sample value that is transparent.
        case gray(Int)
        /// tRNS of an RGB image: the color that is transparent.
        case rgb(Int, Int, Int)
    }

    /// "PNG", "JPEG", "BMP", "GIF", "TIFF", "WEBP", ...
    public var format: String
    public var mode: String
    public var width: Int
    public var height: Int
    /// Samples per pixel in `pixels`.
    public var channels: Int
    /// 8-bit samples. Mode "1" holds 0 or 255. Mode "P" holds palette indexes.
    /// Mode "I;16" holds nothing here; see `samples16`.
    public var pixels: [UInt8]
    /// 16-bit samples for mode "I;16".
    public var samples16: [UInt16]?
    /// RGB triples for mode "P".
    public var palette: [UInt8]?
    public var transparency: Transparency?
    /// Source bit depth per sample, before any widening to 8 bits.
    public var bitDepth: Int

    public init(
        format: String, mode: String, width: Int, height: Int, channels: Int, pixels: [UInt8],
        samples16: [UInt16]? = nil, palette: [UInt8]? = nil, transparency: Transparency? = nil, bitDepth: Int = 8
    ) {
        self.format = format
        self.mode = mode
        self.width = width
        self.height = height
        self.channels = channels
        self.pixels = pixels
        self.samples16 = samples16
        self.palette = palette
        self.transparency = transparency
        self.bitDepth = bitDepth
    }

    /// Pillow `im.convert("RGB")`.
    public func rgb() -> Raster {
        let n = width * height
        var out = [UInt8](repeating: 0, count: n * 3)
        switch mode {
        case "RGB":
            return Raster(width: width, height: height, channels: 3, pixels: pixels)
        case "RGBA":
            for i in 0..<n {
                out[i * 3] = pixels[i * 4]
                out[i * 3 + 1] = pixels[i * 4 + 1]
                out[i * 3 + 2] = pixels[i * 4 + 2]
            }
        case "L", "1":
            if mode == "L", let pal = palette {
                // A gray image that carries a palette converts through it, as Pillow does.
                for i in 0..<n {
                    let p = Int(pixels[i]) * 3
                    if p + 2 < pal.count {
                        out[i * 3] = pal[p]
                        out[i * 3 + 1] = pal[p + 1]
                        out[i * 3 + 2] = pal[p + 2]
                    }
                }
                break
            }
            for i in 0..<n {
                let v = pixels[i]
                out[i * 3] = v
                out[i * 3 + 1] = v
                out[i * 3 + 2] = v
            }
        case "LA":
            for i in 0..<n {
                let v = pixels[i * 2]
                out[i * 3] = v
                out[i * 3 + 1] = v
                out[i * 3 + 2] = v
            }
        case "P":
            let pal = palette ?? []
            for i in 0..<n {
                let p = Int(pixels[i]) * 3
                if p + 2 < pal.count {
                    out[i * 3] = pal[p]
                    out[i * 3 + 1] = pal[p + 1]
                    out[i * 3 + 2] = pal[p + 2]
                }
            }
        case "I;16", "I;16B":
            // Pillow clips: anything above 255 becomes 255.
            let s = samples16 ?? []
            for i in 0..<min(n, s.count) {
                let v = s[i] > 255 ? 255 : UInt8(s[i])
                out[i * 3] = v
                out[i * 3 + 1] = v
                out[i * 3 + 2] = v
            }
        case "CMYK":
            // Pillow: each of R, G, B is (255 - K) scaled by (255 - ink), with a rounded division by 255.
            for i in 0..<n {
                let nk = 255 - Int(pixels[i * 4 + 3])
                for c in 0..<3 {
                    let t = Int(pixels[i * 4 + c]) * nk + 128
                    out[i * 3 + c] = UInt8(nk - (((t >> 8) + t) >> 8))
                }
            }
        default:
            break
        }
        return Raster(width: width, height: height, channels: 3, pixels: out)
    }

    /// Pillow `im.convert("RGBA")`, honoring tRNS the way Pillow does.
    public func rgba() -> Raster {
        let n = width * height
        var out = [UInt8](repeating: 255, count: n * 4)
        switch mode {
        case "RGBA":
            return Raster(width: width, height: height, channels: 4, pixels: pixels)
        case "LA":
            for i in 0..<n {
                let v = pixels[i * 2]
                out[i * 4] = v
                out[i * 4 + 1] = v
                out[i * 4 + 2] = v
                out[i * 4 + 3] = pixels[i * 2 + 1]
            }
        case "P":
            let pal = palette ?? []
            var alpha: [UInt8] = []
            if case .palette(let a)? = transparency { alpha = a }
            for i in 0..<n {
                let idx = Int(pixels[i])
                let p = idx * 3
                if p + 2 < pal.count {
                    out[i * 4] = pal[p]
                    out[i * 4 + 1] = pal[p + 1]
                    out[i * 4 + 2] = pal[p + 2]
                } else {
                    out[i * 4] = 0
                    out[i * 4 + 1] = 0
                    out[i * 4 + 2] = 0
                }
                if idx < alpha.count { out[i * 4 + 3] = alpha[idx] }
            }
        default:
            let base = rgb().pixels
            for i in 0..<n {
                out[i * 4] = base[i * 3]
                out[i * 4 + 1] = base[i * 3 + 1]
                out[i * 4 + 2] = base[i * 3 + 2]
            }
            switch transparency {
            case .gray(let g)? where mode == "L" || mode == "1":
                for i in 0..<n where Int(pixels[i]) == g { out[i * 4 + 3] = 0 }
            case .rgb(let r, let g, let b)? where mode == "RGB":
                for i in 0..<n
                where Int(pixels[i * 3]) == r && Int(pixels[i * 3 + 1]) == g && Int(pixels[i * 3 + 2]) == b {
                    out[i * 4 + 3] = 0
                }
            default:
                break
            }
        }
        return Raster(width: width, height: height, channels: 4, pixels: out)
    }

    /// True when the image carries an alpha channel or a tRNS entry.
    public var hasAlpha: Bool {
        mode == "RGBA" || mode == "LA" || transparency != nil
    }
}

public struct ImageDecodeError: Error, CustomStringConvertible, Sendable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
}
