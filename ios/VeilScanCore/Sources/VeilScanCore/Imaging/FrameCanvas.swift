/// Working image for frame compositing, laid out like Pillow's core image: one byte per pixel
/// for "1", "L" and "P", two for "I;16" (low byte first), four for "LA" (L, L, L, A),
/// "RGB" (R, G, B, pad) and "RGBA".
///
/// The fourth byte of an "RGB" canvas is kept because Pillow pastes four-byte pixels between
/// "RGB" and "RGBA" images as they are, and GIF disposal depends on that.
struct FrameCanvas {
    typealias Box = (x0: Int, y0: Int, x1: Int, y1: Int)

    var mode: String
    var width: Int
    var height: Int
    var px: [UInt8]
    /// 256 RGBA entries when the canvas carries a palette.
    var palette: [UInt8]?
    /// Entries that were set from file data.
    var paletteSize = 0

    var pixelSize: Int { FrameCanvas.pixelSize(mode) }

    static func pixelSize(_ mode: String) -> Int {
        switch mode {
        case "1", "L", "P": return 1
        case "I;16": return 2
        default: return 4
        }
    }
    var area: Int { width * height }

    private static func blankPalette() -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 1024)
        for i in 0..<256 { p[i * 4 + 3] = 255 }
        return p
    }

    /// `Image.core.new`: zero filled. A "P" canvas starts with an all-black opaque palette.
    init(mode: String, width: Int, height: Int) {
        self.mode = mode
        self.width = max(0, width)
        self.height = max(0, height)
        let size = FrameCanvas.pixelSize(mode)
        px = [UInt8](repeating: 0, count: self.width * self.height * size)
        palette = mode == "P" ? FrameCanvas.blankPalette() : nil
    }

    /// `Image.core.fill` with one ink for every pixel.
    init(mode: String, width: Int, height: Int, ink: [UInt8]) {
        self.init(mode: mode, width: width, height: height)
        let size = pixelSize
        if size == 1 {
            if ink[0] != 0 { px = [UInt8](repeating: ink[0], count: px.count) }
        } else {
            px.withUnsafeMutableBufferPointer { p in
                var i = 0
                while i < p.count {
                    p[i] = ink[0]
                    p[i + 1] = ink[1]
                    p[i + 2] = ink[2]
                    p[i + 3] = ink[3]
                    i += 4
                }
            }
        }
    }

    /// `im.putpalette("RGB", "RGB", data)`. An "L" canvas becomes "P".
    mutating func putPalette(rgb: [UInt8]) throws {
        guard mode == "L" || mode == "P" else { throw ImageDecodeError("illegal image mode") }
        let entries = rgb.count / 3
        if entries > 256 { throw ImageDecodeError("invalid palette size") }
        var p = FrameCanvas.blankPalette()
        for i in 0..<entries {
            p[i * 4] = rgb[i * 3]
            p[i * 4 + 1] = rgb[i * 3 + 1]
            p[i * 4 + 2] = rgb[i * 3 + 2]
        }
        palette = p
        paletteSize = entries
        mode = "P"
    }

    /// `im.putpalettealpha(index, alpha)`.
    mutating func putPaletteAlpha(_ index: Int, _ alpha: UInt8) throws {
        guard palette != nil else { throw ImageDecodeError("image has no palette") }
        if index < 0 || index >= 256 { throw ImageDecodeError("palette index out of range") }
        palette![index * 4 + 3] = alpha
    }

    /// `im.putpalettealphas(bytes)`.
    mutating func putPaletteAlphas(_ alphas: [UInt8]) throws {
        guard palette != nil else { throw ImageDecodeError("image has no palette") }
        if alphas.count > 256 { throw ImageDecodeError("invalid palette size") }
        for (i, a) in alphas.enumerated() { palette![i * 4 + 3] = a }
    }

    /// `im.getpalette()` in "RGB": the entries that were set.
    func paletteRGB() throws -> [UInt8] {
        guard let palette else { throw ImageDecodeError("image has no palette") }
        var out = [UInt8](repeating: 0, count: paletteSize * 3)
        for i in 0..<paletteSize {
            out[i * 3] = palette[i * 4]
            out[i * 3 + 1] = palette[i * 4 + 1]
            out[i * 3 + 2] = palette[i * 4 + 2]
        }
        return out
    }

    /// `im.convert(mode)` for the conversions frame compositing uses.
    func converted(to target: String) throws -> FrameCanvas {
        if target == mode { return self }
        var out = FrameCanvas(mode: target, width: width, height: height)
        let n = area
        switch (mode, target) {
        case ("P", "RGB"), ("P", "RGBA"):
            guard let palette else { throw ImageDecodeError("image has no palette") }
            let keepAlpha = target == "RGBA"
            px.withUnsafeBufferPointer { src in
                out.px.withUnsafeMutableBufferPointer { dst in
                    palette.withUnsafeBufferPointer { pal in
                        for i in 0..<n {
                            let e = Int(src[i]) * 4
                            dst[i * 4] = pal[e]
                            dst[i * 4 + 1] = pal[e + 1]
                            dst[i * 4 + 2] = pal[e + 2]
                            dst[i * 4 + 3] = keepAlpha ? pal[e + 3] : 255
                        }
                    }
                }
            }
        case ("L", "RGB"), ("L", "RGBA"), ("L", "LA"), ("1", "RGBA"):
            for i in 0..<n {
                let v = px[i]
                out.px[i * 4] = v
                out.px[i * 4 + 1] = v
                out.px[i * 4 + 2] = v
                out.px[i * 4 + 3] = 255
            }
        case ("RGB", "RGBA"), ("RGBA", "RGB"):
            out.px = px
            var i = 3
            while i < out.px.count {
                out.px[i] = 255
                i += 4
            }
        case ("LA", "RGBA"):
            out.px = px
        default:
            throw ImageDecodeError("conversion from \(mode) to \(target) not supported")
        }
        return out
    }

    /// `im.convert_transparent("LA", value)` of an "L" canvas: alpha 0 where the sample equals `value`.
    func convertedTransparent(gray value: Int) throws -> FrameCanvas {
        guard mode == "L" else {
            throw ImageDecodeError("conversion from \(mode) to LA not supported in convert_transparent")
        }
        var out = try converted(to: "LA")
        for i in 0..<area where Int(px[i]) == value { out.px[i * 4 + 3] = 0 }
        return out
    }

    /// `im.crop(box)`. Parts of the box outside the canvas are zero.
    func cropped(_ box: Box) -> FrameCanvas {
        let w = max(0, box.x1 - box.x0)
        let h = max(0, box.y1 - box.y0)
        var out = FrameCanvas(mode: mode, width: w, height: h)
        out.palette = palette
        out.paletteSize = paletteSize
        let size = pixelSize
        let sx0 = max(0, box.x0)
        let sx1 = min(width, box.x1)
        let sy0 = max(0, box.y0)
        let sy1 = min(height, box.y1)
        if sx1 <= sx0 || sy1 <= sy0 { return out }
        let rowBytes = (sx1 - sx0) * size
        for y in sy0..<sy1 {
            let s = (y * width + sx0) * size
            let d = ((y - box.y0) * w + (sx0 - box.x0)) * size
            out.px.replaceSubrange(d..<d + rowBytes, with: px[s..<s + rowBytes])
        }
        return out
    }

    /// `im.paste(source, box)` and `im.paste(source, box, mask)`. The mask is an "LA" or "RGBA" canvas
    /// whose alpha byte weights source against destination for every byte of the pixel.
    mutating func paste(_ source: FrameCanvas, _ box: Box, mask: FrameCanvas? = nil) throws {
        var xsize = box.x1 - box.x0
        var ysize = box.y1 - box.y0
        let size = pixelSize
        if xsize != source.width || ysize != source.height || size != source.pixelSize {
            throw ImageDecodeError("images do not match")
        }
        if let mask {
            if xsize != mask.width || ysize != mask.height { throw ImageDecodeError("images do not match") }
            if mask.pixelSize != 4 { throw ImageDecodeError("bad transparency mask") }
        }
        var dx0 = box.x0
        var dy0 = box.y0
        var sx0 = 0
        var sy0 = 0
        if dx0 < 0 {
            xsize += dx0
            sx0 = -dx0
            dx0 = 0
        }
        if dx0 + xsize > width { xsize = width - dx0 }
        if dy0 < 0 {
            ysize += dy0
            sy0 = -dy0
            dy0 = 0
        }
        if dy0 + ysize > height { ysize = height - dy0 }
        if xsize <= 0 || ysize <= 0 { return }
        let dstWidth = width
        let srcWidth = source.width
        px.withUnsafeMutableBufferPointer { dst in
            source.px.withUnsafeBufferPointer { src in
                if let mask {
                    mask.px.withUnsafeBufferPointer { m in
                        for y in 0..<ysize {
                            var d = ((dy0 + y) * dstWidth + dx0) * size
                            var s = ((sy0 + y) * srcWidth + sx0) * size
                            var a = ((sy0 + y) * srcWidth + sx0) * 4 + 3
                            for _ in 0..<xsize {
                                let alpha = Int(m[a])
                                if alpha == 255 {
                                    for k in 0..<size { dst[d + k] = src[s + k] }
                                } else if alpha != 0 {
                                    for k in 0..<size {
                                        // Pillow's BLEND: a rounded division by 255.
                                        let t = Int(dst[d + k]) * (255 - alpha) + Int(src[s + k]) * alpha + 128
                                        dst[d + k] = UInt8(((t >> 8) + t) >> 8)
                                    }
                                }
                                d += size
                                s += size
                                a += 4
                            }
                        }
                    }
                } else {
                    let rowBytes = xsize * size
                    for y in 0..<ysize {
                        let d = ((dy0 + y) * dstWidth + dx0) * size
                        let s = ((sy0 + y) * srcWidth + sx0) * size
                        (dst.baseAddress! + d).update(from: src.baseAddress! + s, count: rowBytes)
                    }
                }
            }
        }
    }

    /// Samples in the compact `DecodedImage` layout for a four-byte canvas: 3 for "RGB", 4 for "RGBA".
    func compact(channels: Int) -> [UInt8] {
        if channels == 4 || pixelSize == 1 { return px }
        let n = area
        var out = [UInt8](repeating: 0, count: n * channels)
        px.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for i in 0..<n {
                    for k in 0..<channels { dst[i * channels + k] = src[i * 4 + k] }
                }
            }
        }
        return out
    }
}
