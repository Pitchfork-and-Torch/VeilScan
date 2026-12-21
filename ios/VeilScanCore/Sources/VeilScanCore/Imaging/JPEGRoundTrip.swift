/// The lossy half of a JPEG encode followed by the decode: what a picture looks like
/// after `cv2.imencode(".jpg", ...)` and `cv2.imdecode`. Entropy coding is lossless,
/// so the quantized coefficients go straight from the forward transform to the reader's
/// inverse transform and output stage.
///
/// Follows libjpeg-turbo's compressor at its defaults: YCbCr with 2x2 chroma
/// subsampling, the accurate integer forward DCT (`jfdctint.c`), and quantization by
/// reciprocal multiplication (`jcdctmgr.c`).
enum JPEGRoundTrip {
    /// Annex K table scaled for a quality setting, limited to baseline values
    /// (`jpeg_set_quality` with `force_baseline`).
    static func quantTable(_ basic: [Int], quality: Int) -> [UInt16] {
        let q = min(max(quality, 1), 100)
        let scale = q < 50 ? 5000 / q : 200 - q * 2
        return basic.map { UInt16(min(max(($0 * scale + 50) / 100, 1), 255)) }
    }

    /// Per coefficient divisor state: reciprocal, correction, and shift for a 16-bit
    /// transform word (`compute_reciprocal`).
    struct Divisors {
        var reciprocal = [UInt32](repeating: 0, count: 64)
        var correction = [UInt32](repeating: 0, count: 64)
        var shift = [UInt32](repeating: 0, count: 64)

        init(_ table: [UInt16]) {
            for i in 0..<64 {
                // The transform output carries a factor of eight.
                let divisor = UInt32(table[i]) << 3
                let bits = UInt32(32 - divisor.leadingZeroBitCount) - 1
                var r = 16 + bits
                var fq = (UInt32(1) << r) / divisor
                let fr = (UInt32(1) << r) % divisor
                var c = divisor / 2
                if fr == 0 {
                    fq >>= 1
                    r -= 1
                } else if fr <= divisor / 2 {
                    c += 1
                } else {
                    fq += 1
                }
                reciprocal[i] = fq & 0xFFFF
                correction[i] = c
                shift[i] = r
            }
        }
    }

    private static let f0_298: Int32 = 2446
    private static let f0_390: Int32 = 3196
    private static let f0_541: Int32 = 4433
    private static let f0_765: Int32 = 6270
    private static let f0_899: Int32 = 7373
    private static let f1_175: Int32 = 9633
    private static let f1_501: Int32 = 12299
    private static let f1_847: Int32 = 15137
    private static let f1_961: Int32 = 16069
    private static let f2_053: Int32 = 16819
    private static let f2_562: Int32 = 20995
    private static let f3_072: Int32 = 25172

    /// Forward DCT of one 8x8 block of samples, in place in `data` (`jpeg_fdct_islow`).
    @inline(__always)
    private static func forward(_ data: UnsafeMutablePointer<Int32>) {
        var p = data
        for _ in 0..<8 {
            let tmp0 = p[0] + p[7]
            let tmp7 = p[0] - p[7]
            let tmp1 = p[1] + p[6]
            let tmp6 = p[1] - p[6]
            let tmp2 = p[2] + p[5]
            let tmp5 = p[2] - p[5]
            let tmp3 = p[3] + p[4]
            let tmp4 = p[3] - p[4]

            let tmp10 = tmp0 + tmp3
            let tmp13 = tmp0 - tmp3
            let tmp11 = tmp1 + tmp2
            let tmp12 = tmp1 - tmp2
            p[0] = (tmp10 + tmp11) << 2
            p[4] = (tmp10 - tmp11) << 2
            var z1 = (tmp12 + tmp13) * f0_541
            p[2] = (z1 + tmp13 * f0_765 + (1 << 10)) >> 11
            p[6] = (z1 - tmp12 * f1_847 + (1 << 10)) >> 11

            z1 = tmp4 + tmp7
            let z2 = tmp5 + tmp6
            var z3 = tmp4 + tmp6
            var z4 = tmp5 + tmp7
            let z5 = (z3 + z4) * f1_175
            let t4 = tmp4 * f0_298
            let t5 = tmp5 * f2_053
            let t6 = tmp6 * f3_072
            let t7 = tmp7 * f1_501
            z1 = z1 * -f0_899
            let z2m = z2 * -f2_562
            z3 = z3 * -f1_961 + z5
            z4 = z4 * -f0_390 + z5
            p[7] = (t4 + z1 + z3 + (1 << 10)) >> 11
            p[5] = (t5 + z2m + z4 + (1 << 10)) >> 11
            p[3] = (t6 + z2m + z3 + (1 << 10)) >> 11
            p[1] = (t7 + z1 + z4 + (1 << 10)) >> 11
            p += 8
        }
        p = data
        for _ in 0..<8 {
            let tmp0 = p[0] + p[56]
            let tmp7 = p[0] - p[56]
            let tmp1 = p[8] + p[48]
            let tmp6 = p[8] - p[48]
            let tmp2 = p[16] + p[40]
            let tmp5 = p[16] - p[40]
            let tmp3 = p[24] + p[32]
            let tmp4 = p[24] - p[32]

            let tmp10 = tmp0 + tmp3
            let tmp13 = tmp0 - tmp3
            let tmp11 = tmp1 + tmp2
            let tmp12 = tmp1 - tmp2
            p[0] = (tmp10 + tmp11 + 2) >> 2
            p[32] = (tmp10 - tmp11 + 2) >> 2
            var z1 = (tmp12 + tmp13) * f0_541
            p[16] = (z1 + tmp13 * f0_765 + (1 << 14)) >> 15
            p[48] = (z1 - tmp12 * f1_847 + (1 << 14)) >> 15

            z1 = tmp4 + tmp7
            let z2 = tmp5 + tmp6
            var z3 = tmp4 + tmp6
            var z4 = tmp5 + tmp7
            let z5 = (z3 + z4) * f1_175
            let t4 = tmp4 * f0_298
            let t5 = tmp5 * f2_053
            let t6 = tmp6 * f3_072
            let t7 = tmp7 * f1_501
            z1 = z1 * -f0_899
            let z2m = z2 * -f2_562
            z3 = z3 * -f1_961 + z5
            z4 = z4 * -f0_390 + z5
            p[56] = (t4 + z1 + z3 + (1 << 14)) >> 15
            p[40] = (t5 + z2m + z4 + (1 << 14)) >> 15
            p[24] = (t6 + z2m + z3 + (1 << 14)) >> 15
            p[8] = (t7 + z1 + z4 + (1 << 14)) >> 15
            p += 1
        }
    }

    /// Transform, quantize, and reconstruct every block of one padded sample plane.
    /// `samples` is `blocksWide * 8` by `blocksHigh * 8`; the result goes to `plane`.
    private static func code(
        samples: UnsafePointer<UInt8>, blocksWide: Int, blocksHigh: Int, table: [UInt16],
        plane: UnsafeMutablePointer<UInt8>, stride: Int
    ) {
        let divisors = Divisors(table)
        let work = UnsafeMutablePointer<Int32>.allocate(capacity: 64)
        let scratch = UnsafeMutablePointer<Int32>.allocate(capacity: 64)
        let block = UnsafeMutablePointer<Int16>.allocate(capacity: 64)
        let multipliers = UnsafeMutablePointer<Int16>.allocate(capacity: 64)
        defer {
            work.deallocate()
            scratch.deallocate()
            block.deallocate()
            multipliers.deallocate()
        }
        for i in 0..<64 { multipliers[i] = Int16(truncatingIfNeeded: table[i]) }
        let width = blocksWide * 8
        divisors.reciprocal.withUnsafeBufferPointer { reciprocal in
            divisors.correction.withUnsafeBufferPointer { correction in
                divisors.shift.withUnsafeBufferPointer { shift in
                    for by in 0..<blocksHigh {
                        for bx in 0..<blocksWide {
                            var source = samples + by * 8 * width + bx * 8
                            var w = work
                            for _ in 0..<8 {
                                for x in 0..<8 { w[x] = Int32(source[x]) - 128 }
                                source += width
                                w += 8
                            }
                            forward(work)
                            for i in 0..<64 {
                                let value = work[i]
                                let magnitude = UInt32(value < 0 ? -value : value)
                                let quotient = Int32(
                                    truncatingIfNeeded: ((magnitude &+ correction[i]) &* reciprocal[i]) >> shift[i])
                                block[i] = Int16(truncatingIfNeeded: value < 0 ? -quotient : quotient)
                            }
                            JPEGIDCT.full(block, multipliers, plane + by * 8 * stride + bx * 8, stride, scratch)
                        }
                    }
                }
            }
        }
    }

    /// A frame header for a three component 4:2:0 picture with the given tables: enough
    /// for the reader to lay out its planes and output stage.
    private static func header(width: Int, height: Int, luma: [UInt16], chroma: [UInt16]) -> [UInt8] {
        var out: [UInt8] = [0xFF, 0xD8]
        for (slot, table) in [luma, chroma].enumerated() {
            out += [0xFF, 0xDB, 0x00, 0x43, UInt8(slot)]
            for k in 0..<64 { out.append(UInt8(table[JPEGTables.naturalOrder[k]])) }
        }
        out += [0xFF, 0xC0, 0x00, 0x11, 0x08]
        out += [UInt8(height >> 8), UInt8(height & 0xFF), UInt8(width >> 8), UInt8(width & 0xFF)]
        out += [0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01]
        out += [0xFF, 0xDA, 0x00, 0x0C, 0x03, 0x01, 0x00, 0x02, 0x11, 0x03, 0x11, 0x00, 0x3F, 0x00]
        return out
    }

    static func run(_ rgb: Raster, quality: Int) -> Raster {
        let width = rgb.width
        let height = rgb.height
        let channels = rgb.channels
        guard width > 0, height > 0, width <= 65500, height <= 65500 else { return rgb }
        let luma = quantTable(JPEGTables.luminanceQuant, quality: quality)
        let chroma = quantTable(JPEGTables.chrominanceQuant, quality: quality)
        let decoder = JPEGDecoder(header(width: width, height: height, luma: luma, chroma: chroma), feed: .stepped(65536))
        do {
            try decoder.readHeader()
            try decoder.start(denominator: 1, grayOutput: false, coefficientsOnly: false)
        } catch {
            return rgb
        }
        let y = decoder.components[0]
        let c = decoder.components[1]
        guard let yPlane = y.plane, let cbPlane = c.plane, let crPlane = decoder.components[2].plane else { return rgb }

        let lumaWidth = y.widthInBlocks * 8
        let lumaHeight = y.heightInBlocks * 8
        let chromaWidth = c.widthInBlocks * 8
        let chromaHeight = c.heightInBlocks * 8
        let lumaSamples = UnsafeMutablePointer<UInt8>.allocate(capacity: lumaWidth * lumaHeight)
        let cbSamples = UnsafeMutablePointer<UInt8>.allocate(capacity: chromaWidth * chromaHeight)
        let crSamples = UnsafeMutablePointer<UInt8>.allocate(capacity: chromaWidth * chromaHeight)
        // Two full resolution chroma rows, widened to twice the subsampled width.
        let wide = chromaWidth * 2
        let cbRows = UnsafeMutablePointer<UInt8>.allocate(capacity: wide * 2)
        let crRows = UnsafeMutablePointer<UInt8>.allocate(capacity: wide * 2)
        defer {
            lumaSamples.deallocate()
            cbSamples.deallocate()
            crSamples.deallocate()
            cbRows.deallocate()
            crRows.deallocate()
        }

        let green = channels >= 3 ? 1 : 0
        let blue = channels >= 3 ? 2 : 0
        let chromaRows = (height + 1) / 2
        rgb.pixels.withUnsafeBufferPointer { buffer in
            let pixels = buffer.baseAddress!
            for cy in 0..<chromaRows {
                for half in 0..<2 {
                    // An odd height pairs the last row with a copy of itself.
                    let row = min(cy * 2 + half, height - 1)
                    var p = pixels + row * width * channels
                    let yRow = lumaSamples + row * lumaWidth
                    let cbRow = cbRows + half * wide
                    let crRow = crRows + half * wide
                    for x in 0..<width {
                        let r = Int32(p[0])
                        let g = Int32(p[green])
                        let b = Int32(p[blue])
                        yRow[x] = UInt8(truncatingIfNeeded: (19595 * r + 38470 * g + 7471 * b + 32768) >> 16)
                        cbRow[x] = UInt8(
                            truncatingIfNeeded: (-11059 * r - 21709 * g + 32768 * b + (128 << 16) + 32767) >> 16)
                        crRow[x] = UInt8(
                            truncatingIfNeeded: (32768 * r - 27439 * g - 5329 * b + (128 << 16) + 32767) >> 16)
                        p += channels
                    }
                    if width < lumaWidth {
                        (yRow + width).update(repeating: yRow[width - 1], count: lumaWidth - width)
                    }
                    if width < wide {
                        (cbRow + width).update(repeating: cbRow[width - 1], count: wide - width)
                        (crRow + width).update(repeating: crRow[width - 1], count: wide - width)
                    }
                }
                let cbOut = cbSamples + cy * chromaWidth
                let crOut = crSamples + cy * chromaWidth
                var bias: Int32 = 1
                for x in 0..<chromaWidth {
                    let i = 2 * x
                    cbOut[x] = UInt8(
                        truncatingIfNeeded: (Int32(cbRows[i]) + Int32(cbRows[i + 1]) + Int32(cbRows[wide + i])
                            + Int32(cbRows[wide + i + 1]) + bias) >> 2)
                    crOut[x] = UInt8(
                        truncatingIfNeeded: (Int32(crRows[i]) + Int32(crRows[i + 1]) + Int32(crRows[wide + i])
                            + Int32(crRows[wide + i + 1]) + bias) >> 2)
                    bias ^= 3
                }
            }
        }
        // Rows below the picture repeat the last row of each plane.
        for row in height..<lumaHeight {
            (lumaSamples + row * lumaWidth).update(from: lumaSamples + (height - 1) * lumaWidth, count: lumaWidth)
        }
        for row in chromaRows..<chromaHeight {
            (cbSamples + row * chromaWidth).update(from: cbSamples + (chromaRows - 1) * chromaWidth, count: chromaWidth)
            (crSamples + row * chromaWidth).update(from: crSamples + (chromaRows - 1) * chromaWidth, count: chromaWidth)
        }

        code(
            samples: lumaSamples, blocksWide: y.widthInBlocks, blocksHigh: y.heightInBlocks, table: luma,
            plane: yPlane, stride: y.planeStride)
        code(
            samples: cbSamples, blocksWide: c.widthInBlocks, blocksHigh: c.heightInBlocks, table: chroma,
            plane: cbPlane, stride: c.planeStride)
        code(
            samples: crSamples, blocksWide: c.widthInBlocks, blocksHigh: c.heightInBlocks, table: chroma,
            plane: crPlane, stride: c.planeStride)
        let (pixels, _) = decoder.render(.native)
        return Raster(width: width, height: height, channels: 3, pixels: pixels)
    }
}
