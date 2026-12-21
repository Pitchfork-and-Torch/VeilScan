/// Pillow raw-mode row unpackers and the raw tile decoder.
///
/// A reader names a (mode, rawmode) pair the way Pillow's plugins do, and rows come out in the
/// compact layout `DecodedImage` uses: one byte for "1", "L", "P"; two for "LA" and the 16-bit
/// gray modes (little-endian); three for "RGB"; four for "RGBA" and "CMYK".
struct RawUnpacker {
    enum Kind {
        case copy(Int)
        case bits1(invert: Bool, reversed: Bool)
        case nonzero
        case grayBits(depth: Int, invert: Bool, reversed: Bool)
        case gray8(invert: Bool, reversed: Bool)
        case indexBits(depth: Int)
        case bitflip(Int)
        /// Take `count` bytes from each pixel of `step` source bytes, starting at `first`, `stride` apart.
        case pick(count: Int, step: Int, first: Int, stride: Int)
        /// Source byte positions of the output samples within one pixel of `step` bytes.
        case order([Int], step: Int)
        case bgr15
        case bgr16
        case premultiplied(step: Int, first: Int, stride: Int)
        case gray12
        case swap16
        case flip16
    }

    let kind: Kind
    /// Source bits per pixel, as the raw decoder counts them.
    let bits: Int
    /// Output bytes per pixel.
    let outBytes: Int

    /// Output bytes per pixel for a Pillow mode in the compact layout. Nil for a mode this module does not hold.
    static func channels(mode: String) -> Int? {
        switch mode {
        case "1", "L", "P": return 1
        case "LA", "I;16", "I;16B": return 2
        case "RGB": return 3
        case "RGBA", "CMYK": return 4
        default: return nil
        }
    }

    /// The unpacker Pillow registers for the pair, or nil ("unknown raw mode for given image mode").
    static func find(mode: String, rawmode: String) -> RawUnpacker? {
        func make(_ kind: Kind, _ bits: Int) -> RawUnpacker? {
            guard let out = channels(mode: mode) else { return nil }
            return RawUnpacker(kind: kind, bits: bits, outBytes: out)
        }
        switch (mode, rawmode) {
        case ("1", "1"): return make(.bits1(invert: false, reversed: false), 1)
        case ("1", "1;I"): return make(.bits1(invert: true, reversed: false), 1)
        case ("1", "1;R"): return make(.bits1(invert: false, reversed: true), 1)
        case ("1", "1;IR"): return make(.bits1(invert: true, reversed: true), 1)
        case ("1", "1;8"), ("1", "L"): return make(.nonzero, 8)

        case ("L", "L"): return make(.copy(1), 8)
        case ("L", "L;I"): return make(.gray8(invert: true, reversed: false), 8)
        case ("L", "L;R"): return make(.gray8(invert: false, reversed: true), 8)
        case ("L", "L;IR"): return make(.gray8(invert: true, reversed: true), 8)
        case ("L", "L;2"): return make(.grayBits(depth: 2, invert: false, reversed: false), 2)
        case ("L", "L;2I"): return make(.grayBits(depth: 2, invert: true, reversed: false), 2)
        case ("L", "L;2R"): return make(.grayBits(depth: 2, invert: false, reversed: true), 2)
        case ("L", "L;2IR"): return make(.grayBits(depth: 2, invert: true, reversed: true), 2)
        case ("L", "L;4"): return make(.grayBits(depth: 4, invert: false, reversed: false), 4)
        case ("L", "L;4I"): return make(.grayBits(depth: 4, invert: true, reversed: false), 4)
        case ("L", "L;4R"): return make(.grayBits(depth: 4, invert: false, reversed: true), 4)
        case ("L", "L;4IR"): return make(.grayBits(depth: 4, invert: true, reversed: true), 4)
        case ("L", "LX"), ("L", "L;16B"): return make(.pick(count: 1, step: 2, first: 0, stride: 1), 16)
        case ("L", "L;16"): return make(.pick(count: 1, step: 2, first: 1, stride: 1), 16)

        case ("LA", "LA"): return make(.copy(2), 16)

        case ("P", "P"): return make(.copy(1), 8)
        case ("P", "P;1"): return make(.indexBits(depth: 1), 1)
        case ("P", "P;2"): return make(.indexBits(depth: 2), 2)
        case ("P", "P;4"): return make(.indexBits(depth: 4), 4)
        case ("P", "P;R"): return make(.bitflip(1), 8)
        case ("P", "PX"): return make(.pick(count: 1, step: 2, first: 0, stride: 1), 16)

        case ("RGB", "RGB"): return make(.copy(3), 24)
        case ("RGB", "RGB;R"): return make(.bitflip(3), 24)
        case ("RGB", "RGBX"): return make(.pick(count: 3, step: 4, first: 0, stride: 1), 32)
        case ("RGB", "RGBXX"): return make(.pick(count: 3, step: 5, first: 0, stride: 1), 40)
        case ("RGB", "RGBXXX"): return make(.pick(count: 3, step: 6, first: 0, stride: 1), 48)
        case ("RGB", "RGB;16L"), ("RGB", "RGB;16N"): return make(.pick(count: 3, step: 6, first: 1, stride: 2), 48)
        case ("RGB", "RGB;16B"): return make(.pick(count: 3, step: 6, first: 0, stride: 2), 48)
        case ("RGB", "RGBX;16L"), ("RGB", "RGBX;16N"):
            return make(.pick(count: 3, step: 8, first: 1, stride: 2), 64)
        case ("RGB", "RGBX;16B"): return make(.pick(count: 3, step: 8, first: 0, stride: 2), 64)
        case ("RGB", "BGR"): return make(.order([2, 1, 0], step: 3), 24)
        case ("RGB", "BGRX"): return make(.order([2, 1, 0], step: 4), 32)
        case ("RGB", "XBGR"): return make(.order([3, 2, 1], step: 4), 32)
        case ("RGB", "BGXR"): return make(.order([3, 1, 0], step: 4), 32)
        case ("RGB", "BGR;15"): return make(.bgr15, 16)
        case ("RGB", "BGR;16"): return make(.bgr16, 16)

        case ("RGBA", "RGBA"): return make(.copy(4), 32)
        case ("RGBA", "RGBAX"): return make(.pick(count: 4, step: 5, first: 0, stride: 1), 40)
        case ("RGBA", "RGBAXX"): return make(.pick(count: 4, step: 6, first: 0, stride: 1), 48)
        case ("RGBA", "RGBA;16L"), ("RGBA", "RGBA;16N"):
            return make(.pick(count: 4, step: 8, first: 1, stride: 2), 64)
        case ("RGBA", "RGBA;16B"): return make(.pick(count: 4, step: 8, first: 0, stride: 2), 64)
        case ("RGBA", "RGBa"): return make(.premultiplied(step: 4, first: 0, stride: 1), 32)
        case ("RGBA", "RGBaX"): return make(.premultiplied(step: 5, first: 0, stride: 1), 40)
        case ("RGBA", "RGBaXX"): return make(.premultiplied(step: 6, first: 0, stride: 1), 48)
        case ("RGBA", "RGBa;16L"), ("RGBA", "RGBa;16N"):
            return make(.premultiplied(step: 8, first: 1, stride: 2), 64)
        case ("RGBA", "RGBa;16B"): return make(.premultiplied(step: 8, first: 0, stride: 2), 64)
        case ("RGBA", "BGRA"): return make(.order([2, 1, 0, 3], step: 4), 32)
        case ("RGBA", "ABGR"): return make(.order([3, 2, 1, 0], step: 4), 32)
        case ("RGBA", "BGAR"): return make(.order([3, 1, 0, 2], step: 4), 32)

        case ("CMYK", "CMYK"): return make(.copy(4), 32)
        case ("CMYK", "CMYKX"): return make(.pick(count: 4, step: 5, first: 0, stride: 1), 40)
        case ("CMYK", "CMYKXX"): return make(.pick(count: 4, step: 6, first: 0, stride: 1), 48)
        case ("CMYK", "CMYK;16L"), ("CMYK", "CMYK;16N"):
            return make(.pick(count: 4, step: 8, first: 1, stride: 2), 64)
        case ("CMYK", "CMYK;16B"): return make(.pick(count: 4, step: 8, first: 0, stride: 2), 64)

        case ("I;16", "I;16"), ("I;16", "I;16N"), ("I;16B", "I;16B"): return make(.copy(2), 16)
        case ("I;16", "I;16B"), ("I;16B", "I;16N"), ("I;16B", "I;16"): return make(.swap16, 16)
        case ("I;16", "I;16R"): return make(.flip16, 16)
        case ("I;16", "I;12"): return make(.gray12, 12)
        default: return nil
        }
    }

    static let bitflip: [UInt8] = (0..<256).map { v -> UInt8 in
        var r = 0
        for b in 0..<8 where v & (1 << b) != 0 { r |= 0x80 >> b }
        return UInt8(r)
    }

    /// Source bytes one row of `pixels` occupies.
    func rowBytes(_ pixels: Int) -> Int {
        (pixels * bits + 7) / 8
    }

    /// Unpack one row. `src` must hold `rowBytes(pixels)` bytes and `dst` `pixels * outBytes`.
    func unpack(_ dst: UnsafeMutablePointer<UInt8>, _ src: UnsafePointer<UInt8>, _ pixels: Int) {
        switch kind {
        case .copy(let n):
            dst.update(from: src, count: pixels * n)
        case .bits1(let invert, let reversed):
            for x in 0..<pixels {
                let byte = src[x >> 3]
                let bit = reversed ? (byte >> UInt8(x & 7)) & 1 : (byte >> UInt8(7 - (x & 7))) & 1
                dst[x] = (bit != 0) != invert ? 255 : 0
            }
        case .nonzero:
            for x in 0..<pixels { dst[x] = src[x] != 0 ? 255 : 0 }
        case .grayBits(let depth, let invert, let reversed):
            let scale = depth == 2 ? 0x55 : 0x11
            let mask = (1 << depth) - 1
            let perByte = 8 / depth
            for x in 0..<pixels {
                var byte = src[x / perByte]
                if reversed { byte = RawUnpacker.bitflip[Int(byte)] }
                if invert { byte = ~byte }
                let shift = 8 - depth - (x % perByte) * depth
                dst[x] = UInt8(((Int(byte) >> shift) & mask) * scale)
            }
        case .gray8(let invert, let reversed):
            for x in 0..<pixels {
                var byte = src[x]
                if reversed { byte = RawUnpacker.bitflip[Int(byte)] }
                dst[x] = invert ? ~byte : byte
            }
        case .indexBits(let depth):
            let mask = (1 << depth) - 1
            let perByte = 8 / depth
            for x in 0..<pixels {
                let shift = 8 - depth - (x % perByte) * depth
                dst[x] = UInt8((Int(src[x / perByte]) >> shift) & mask)
            }
        case .bitflip(let n):
            for i in 0..<pixels * n { dst[i] = RawUnpacker.bitflip[Int(src[i])] }
        case .pick(let count, let step, let first, let stride):
            var s = first
            var d = 0
            for _ in 0..<pixels {
                for k in 0..<count { dst[d + k] = src[s + k * stride] }
                s += step
                d += count
            }
        case .order(let order, let step):
            let count = order.count
            var s = 0
            var d = 0
            if count == 3 {
                let a = order[0]
                let b = order[1]
                let c = order[2]
                for _ in 0..<pixels {
                    dst[d] = src[s + a]
                    dst[d + 1] = src[s + b]
                    dst[d + 2] = src[s + c]
                    s += step
                    d += 3
                }
            } else {
                for _ in 0..<pixels {
                    for k in 0..<count { dst[d + k] = src[s + order[k]] }
                    s += step
                    d += count
                }
            }
        case .bgr15:
            for x in 0..<pixels {
                let p = Int(src[x * 2]) | (Int(src[x * 2 + 1]) << 8)
                dst[x * 3] = UInt8(((p >> 10) & 31) * 255 / 31)
                dst[x * 3 + 1] = UInt8(((p >> 5) & 31) * 255 / 31)
                dst[x * 3 + 2] = UInt8((p & 31) * 255 / 31)
            }
        case .bgr16:
            for x in 0..<pixels {
                let p = Int(src[x * 2]) | (Int(src[x * 2 + 1]) << 8)
                dst[x * 3] = UInt8(((p >> 11) & 31) * 255 / 31)
                dst[x * 3 + 1] = UInt8(((p >> 5) & 63) * 255 / 63)
                dst[x * 3 + 2] = UInt8((p & 31) * 255 / 31)
            }
        case .premultiplied(let step, let first, let stride):
            // Pillow divides the color back out, truncating, and zeroes a fully transparent pixel.
            var s = first
            var d = 0
            for _ in 0..<pixels {
                let a = Int(src[s + 3 * stride])
                if a == 0 {
                    dst[d] = 0
                    dst[d + 1] = 0
                    dst[d + 2] = 0
                    dst[d + 3] = 0
                } else if a == 255 {
                    dst[d] = src[s]
                    dst[d + 1] = src[s + stride]
                    dst[d + 2] = src[s + 2 * stride]
                    dst[d + 3] = 255
                } else {
                    dst[d] = UInt8(min(255, Int(src[s]) * 255 / a))
                    dst[d + 1] = UInt8(min(255, Int(src[s + stride]) * 255 / a))
                    dst[d + 2] = UInt8(min(255, Int(src[s + 2 * stride]) * 255 / a))
                    dst[d + 3] = UInt8(a)
                }
                s += step
                d += 4
            }
        case .gray12:
            var s = 0
            var x = 0
            while x < pixels - 1 {
                let a = (Int(src[s]) << 4) + (Int(src[s + 1]) >> 4)
                let b = (Int(src[s + 1] & 0x0F) << 8) + Int(src[s + 2])
                dst[x * 2] = UInt8(a & 255)
                dst[x * 2 + 1] = UInt8(a >> 8)
                dst[x * 2 + 2] = UInt8(b & 255)
                dst[x * 2 + 3] = UInt8(b >> 8)
                s += 3
                x += 2
            }
            if x == pixels - 1 {
                let a = (Int(src[s]) << 4) + (Int(src[s + 1]) >> 4)
                dst[x * 2] = UInt8(a & 255)
                dst[x * 2 + 1] = UInt8(a >> 8)
            }
        case .swap16:
            for x in 0..<pixels {
                dst[x * 2] = src[x * 2 + 1]
                dst[x * 2 + 1] = src[x * 2]
            }
        case .flip16:
            for i in 0..<pixels * 2 { dst[i] = RawUnpacker.bitflip[Int(src[i])] }
        }
    }
}

/// Pillow codec status values and the text `ImageFile.load` raises for them.
enum CodecStatus {
    static let overrun = -1
    static let broken = -2
    static let unknown = -3
    static let config = -8
    static let memory = -9

    static func error(_ code: Int) -> ImageDecodeError {
        let text: String
        switch code {
        case overrun: text = "buffer overrun"
        case broken: text = "broken data stream"
        case unknown: text = "unrecognized data stream contents"
        case config: text = "codec configuration error"
        case memory: text = "out of memory"
        default: text = "decoder error \(code)"
        }
        return ImageDecodeError("\(text) when reading image file")
    }

    static func truncated(_ unprocessed: Int) -> ImageDecodeError {
        ImageDecodeError("image file is truncated (\(unprocessed) bytes not processed)")
    }
}

/// Destination of a tile decode: a compact pixel buffer and the box a tile fills.
struct TileTarget {
    var width: Int
    var height: Int
    var channels: Int
}

/// One "raw" tile of `ImageFile.load`: rows of `rowBytes` source bytes, `stride - rowBytes` padding
/// between rows, read from `offset` to the end of the file.
///
/// Returns the codec status of the tile (0 when complete). A file that ends before the tile is
/// complete throws the truncation error with the byte count Pillow reports.
func decodeRawTile(
    data: [UInt8], offset: Int, unpacker: RawUnpacker, stride: Int, ystep: Int,
    box: (x0: Int, y0: Int, x1: Int, y1: Int), into pixels: inout [UInt8], target: TileTarget
) throws -> Int {
    let xsize = box.x1 - box.x0
    let ysize = box.y1 - box.y0
    if xsize <= 0 || box.x1 > target.width || ysize <= 0 || box.y1 > target.height || box.x0 < 0 || box.y0 < 0 {
        throw ImageDecodeError("tile cannot extend outside image")
    }
    let available = max(0, data.count - max(0, offset))
    if available == 0 || offset < 0 { throw CodecStatus.truncated(0) }
    let rowBytes = unpacker.rowBytes(xsize)
    var skip = 0
    if stride != 0 {
        skip = stride - rowBytes
        if skip < 0 { return CodecStatus.config }
    }
    // The last row needs no padding after it.
    let rowsPresent = min(ysize, (available + skip) / (rowBytes + skip))
    let out = target.channels
    data.withUnsafeBufferPointer { src in
        pixels.withUnsafeMutableBufferPointer { dst in
            var y = ystep < 0 ? ysize - 1 : 0
            var pos = offset
            for _ in 0..<rowsPresent {
                unpacker.unpack(
                    dst.baseAddress! + ((box.y0 + y) * target.width + box.x0) * out, src.baseAddress! + pos, xsize)
                pos += rowBytes + skip
                y += ystep < 0 ? -1 : 1
            }
        }
    }
    if rowsPresent < ysize {
        var consumed = rowsPresent * (rowBytes + skip)
        // Padding after a row is consumed only when all of it is present.
        if consumed > available { consumed -= skip }
        throw CodecStatus.truncated(available - consumed)
    }
    return 0
}
