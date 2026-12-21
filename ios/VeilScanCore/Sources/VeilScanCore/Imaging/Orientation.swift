/// EXIF orientation applied to pixels, the way Pillow's `ImageOps.exif_transpose` does it.
enum Transpose {
    /// True for the orientations that swap width and height.
    static func swapsAxes(_ orientation: Int) -> Bool {
        orientation >= 5 && orientation <= 8
    }

    /// Move `unit`-byte pixels of a `width` x `height` image into their place for `orientation`
    /// (2...8). Any other value returns the input.
    static func apply<T>(_ src: [T], width: Int, height: Int, unit: Int, orientation: Int) -> [T] {
        guard orientation >= 2 && orientation <= 8, width > 0, height > 0, src.count >= width * height * unit else {
            return src
        }
        let swap = swapsAxes(orientation)
        let outWidth = swap ? height : width
        let outHeight = swap ? width : height
        var out = src
        src.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { d in
                var o = 0
                for y in 0..<outHeight {
                    for x in 0..<outWidth {
                        let sx: Int
                        let sy: Int
                        switch orientation {
                        case 2:
                            // Mirror left to right.
                            sx = width - 1 - x
                            sy = y
                        case 3:
                            // Half turn.
                            sx = width - 1 - x
                            sy = height - 1 - y
                        case 4:
                            // Mirror top to bottom.
                            sx = x
                            sy = height - 1 - y
                        case 5:
                            // Mirror across the main diagonal.
                            sx = y
                            sy = x
                        case 6:
                            // Quarter turn clockwise.
                            sx = y
                            sy = height - 1 - x
                        case 7:
                            // Mirror across the other diagonal.
                            sx = width - 1 - y
                            sy = height - 1 - x
                        default:
                            // Quarter turn counterclockwise.
                            sx = width - 1 - y
                            sy = x
                        }
                        var i = (sy * width + sx) * unit
                        for _ in 0..<unit {
                            d[o] = s[i]
                            o += 1
                            i += 1
                        }
                    }
                }
            }
        }
        return out
    }
}

extension Raster {
    /// `ImageOps.exif_transpose` for an EXIF orientation of 2...8. Any other value returns the raster as is.
    public func exifTransposed(_ orientation: Int) -> Raster {
        guard orientation >= 2 && orientation <= 8 else { return self }
        let swap = Transpose.swapsAxes(orientation)
        return Raster(
            width: swap ? height : width, height: swap ? width : height, channels: channels,
            pixels: Transpose.apply(pixels, width: width, height: height, unit: channels, orientation: orientation))
    }
}

extension DecodedImage {
    /// `ImageOps.exif_transpose` for an EXIF orientation of 2...8, keeping mode, palette and transparency.
    public func exifTransposed(_ orientation: Int) -> DecodedImage {
        guard orientation >= 2 && orientation <= 8 else { return self }
        var out = self
        if Transpose.swapsAxes(orientation) {
            out.width = height
            out.height = width
        }
        if !pixels.isEmpty {
            out.pixels = Transpose.apply(pixels, width: width, height: height, unit: channels, orientation: orientation)
        }
        if let s = samples16 {
            out.samples16 = Transpose.apply(s, width: width, height: height, unit: 1, orientation: orientation)
        }
        return out
    }
}
