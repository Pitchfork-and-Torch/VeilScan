/// One tile of a large image: rows `y1..<y2`, columns `x1..<x2`.
public struct TileRect: Equatable, Sendable {
    public var y1: Int
    public var x1: Int
    public var y2: Int
    public var x2: Int

    public init(y1: Int, x1: Int, y2: Int, x2: Int) {
        self.y1 = y1
        self.x1 = x1
        self.y2 = y2
        self.x2 = x2
    }

    public var width: Int { x2 - x1 }
    public var height: Int { y2 - y1 }
}

/// Port of the loading half of `veilscan.image_io`.
public enum ImageLoading {
    /// Port of `load_rgb_bytes`: decode, then bring the image to 8-bit RGB.
    public static func loadRGB(_ data: [UInt8]) throws -> Raster {
        rgb(from: try ImageCodec.decode(data))
    }

    /// An image with a real alpha channel is composited over white. Every other mode,
    /// palette transparency included, converts to RGB with its alpha dropped.
    public static func rgb(from image: DecodedImage) -> Raster {
        guard image.mode == "RGBA" else { return image.rgb() }
        let n = image.width * image.height
        var out = [UInt8](repeating: 0, count: n * 3)
        image.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for i in 0..<n {
                    let a = UInt32(src[i * 4 + 3])
                    let white = 255 * (255 - a) + 128
                    for c in 0..<3 {
                        // Pillow's paste: round(bg * (255 - a) / 255 + fg * a / 255) in integers.
                        let t = white + UInt32(src[i * 4 + c]) * a
                        dst[i * 3 + c] = UInt8(((t >> 8) + t) >> 8)
                    }
                }
            }
        }
        return Raster(width: image.width, height: image.height, channels: 3, pixels: out)
    }

    /// Port of `tiles`: one rectangle when the image fits in a tile, otherwise a grid of
    /// overlapping tiles whose last row and column are pulled back inside the image.
    public static func tiles(width w: Int, height h: Int, tile: Int, overlap: Int) -> [TileRect] {
        if max(h, w) <= tile { return [TileRect(y1: 0, x1: 0, y2: h, x2: w)] }
        let step = max(1, tile - overlap)
        var out: [TileRect] = []
        var y = 0
        while y < h {
            var x = 0
            let y2 = min(h, y + tile)
            let y1 = (y2 - y < tile && y != 0) ? max(0, y2 - tile) : y
            while x < w {
                let x2 = min(w, x + tile)
                let x1 = (x2 - x < tile && x != 0) ? max(0, x2 - tile) : x
                out.append(TileRect(y1: y1, x1: x1, y2: y2, x2: x2))
                if x2 >= w { break }
                x += step
            }
            if y2 >= h { break }
            y += step
        }
        return out
    }
}
