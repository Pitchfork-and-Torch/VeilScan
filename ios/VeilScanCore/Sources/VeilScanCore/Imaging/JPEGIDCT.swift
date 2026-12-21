/// Inverse DCTs matched to libjpeg-turbo's accurate integer method (`jidctint.c`,
/// `jidctred.c`).
///
/// The reference build runs the full-size transform through its x86-64 SIMD routine.
/// For ordinary data that routine and the C code agree to the bit. For coefficients far
/// outside the range an encoder produces they differ: the SIMD code multiplies and adds
/// in 16-bit lanes that wrap, saturates when it narrows, and clamps the result instead
/// of indexing a range table. This file follows the SIMD arithmetic, because that is
/// what damaged files decode through.
enum JPEGIDCT {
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

    /// libjpeg's post-IDCT range table, indexed by `value & 1023`: clamps to 0...255
    /// after adding 128, for inputs within about four times the sample range.
    static let rangeLimit: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 1024)
        for i in 0..<128 { table[i] = UInt8(i + 128) }
        for i in 128..<512 { table[i] = 255 }
        for i in 896..<1024 { table[i] = UInt8(i - 896) }
        return table
    }()

    @inline(__always)
    private static func wrap16(_ x: Int32) -> Int32 { Int32(Int16(truncatingIfNeeded: x)) }

    @inline(__always)
    private static func saturate16(_ x: Int32) -> Int32 { x > 32767 ? 32767 : (x < -32768 ? -32768 : x) }

    /// One 8-point pass. Inputs are 16-bit values; outputs are descaled and saturated
    /// to 16 bits.
    @inline(__always)
    private static func pass(
        _ in0: Int32, _ in1: Int32, _ in2: Int32, _ in3: Int32, _ in4: Int32, _ in5: Int32, _ in6: Int32,
        _ in7: Int32, _ round: Int32, _ shift: Int32
    ) -> (Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32) {
        let even3 = in2 &* (f0_541 + f0_765) &+ in6 &* f0_541
        let even2 = in2 &* f0_541 &+ in6 &* (f0_541 - f1_847)
        let sum = wrap16(in0 &+ in4) << 13
        let difference = wrap16(in0 &- in4) << 13
        let tmp10 = sum &+ even3
        let tmp13 = sum &- even3
        let tmp11 = difference &+ even2
        let tmp12 = difference &- even2

        let z3 = wrap16(in7 &+ in3)
        let z4 = wrap16(in5 &+ in1)
        let z3n = z3 &* (f1_175 - f1_961) &+ z4 &* f1_175
        let z4n = z3 &* f1_175 &+ z4 &* (f1_175 - f0_390)
        let odd0 = in7 &* (f0_298 - f0_899) &+ in1 &* (-f0_899) &+ z3n
        let odd1 = in5 &* (f2_053 - f2_562) &+ in3 &* (-f2_562) &+ z4n
        let odd2 = in3 &* (f3_072 - f2_562) &+ in5 &* (-f2_562) &+ z3n
        let odd3 = in1 &* (f1_501 - f0_899) &+ in7 &* (-f0_899) &+ z4n

        return (
            saturate16((tmp10 &+ odd3 &+ round) >> shift),
            saturate16((tmp11 &+ odd2 &+ round) >> shift),
            saturate16((tmp12 &+ odd1 &+ round) >> shift),
            saturate16((tmp13 &+ odd0 &+ round) >> shift),
            saturate16((tmp13 &- odd0 &+ round) >> shift),
            saturate16((tmp12 &- odd1 &+ round) >> shift),
            saturate16((tmp11 &- odd2 &+ round) >> shift),
            saturate16((tmp10 &- odd3 &+ round) >> shift)
        )
    }

    @inline(__always)
    private static func sample(_ x: Int32) -> UInt8 {
        UInt8(truncatingIfNeeded: (x > 127 ? 127 : (x < -128 ? -128 : x)) + 128)
    }

    /// 8x8 block to 8x8 samples.
    static func full(
        _ coef: UnsafePointer<Int16>, _ quant: UnsafePointer<Int16>, _ out: UnsafeMutablePointer<UInt8>,
        _ stride: Int, _ ws: UnsafeMutablePointer<Int32>
    ) {
        var rest: Int16 = 0
        for i in 8..<64 { rest |= coef[i] }
        if rest == 0 {
            // Only the first coefficient row is set: each column is constant. The SIMD
            // routine takes this shortcut with a 16-bit shift, which wraps.
            for c in 0..<8 {
                let value = wrap16(wrap16(Int32(coef[c]) &* Int32(quant[c])) << 2)
                var r = c
                while r < 64 {
                    ws[r] = value
                    r += 8
                }
            }
        } else {
            for c in 0..<8 {
                let in0 = wrap16(Int32(coef[c]) &* Int32(quant[c]))
                if coef[c + 8] | coef[c + 16] | coef[c + 24] | coef[c + 32] | coef[c + 40] | coef[c + 48]
                    | coef[c + 56] == 0
                {
                    let value = saturate16(in0 << 2)
                    var r = c
                    while r < 64 {
                        ws[r] = value
                        r += 8
                    }
                    continue
                }
                let o = pass(
                    in0,
                    wrap16(Int32(coef[c + 8]) &* Int32(quant[c + 8])),
                    wrap16(Int32(coef[c + 16]) &* Int32(quant[c + 16])),
                    wrap16(Int32(coef[c + 24]) &* Int32(quant[c + 24])),
                    wrap16(Int32(coef[c + 32]) &* Int32(quant[c + 32])),
                    wrap16(Int32(coef[c + 40]) &* Int32(quant[c + 40])),
                    wrap16(Int32(coef[c + 48]) &* Int32(quant[c + 48])),
                    wrap16(Int32(coef[c + 56]) &* Int32(quant[c + 56])),
                    1 << 10, 11)
                ws[c] = o.0
                ws[c + 8] = o.1
                ws[c + 16] = o.2
                ws[c + 24] = o.3
                ws[c + 32] = o.4
                ws[c + 40] = o.5
                ws[c + 48] = o.6
                ws[c + 56] = o.7
            }
        }

        var row = out
        var w = ws
        for _ in 0..<8 {
            if w[1] | w[2] | w[3] | w[4] | w[5] | w[6] | w[7] == 0 {
                let value = sample(((w[0] << 13) &+ (1 << 17)) >> 18)
                row.update(repeating: value, count: 8)
            } else {
                let o = pass(w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7], 1 << 17, 18)
                row[0] = sample(o.0)
                row[1] = sample(o.1)
                row[2] = sample(o.2)
                row[3] = sample(o.3)
                row[4] = sample(o.4)
                row[5] = sample(o.5)
                row[6] = sample(o.6)
                row[7] = sample(o.7)
            }
            row += stride
            w += 8
        }
    }

    /// 8x8 block to 4x4 samples (`jsimd_idct_4x4_sse2`).
    static func half(
        _ coef: UnsafePointer<Int16>, _ quant: UnsafePointer<Int16>, _ out: UnsafeMutablePointer<UInt8>,
        _ stride: Int, _ ws: UnsafeMutablePointer<Int32>
    ) {
        // Coefficient row 4 plays no part in this transform, not even in the shortcut test.
        var rest: Int16 = 0
        for i in 8..<32 { rest |= coef[i] }
        for i in 40..<64 { rest |= coef[i] }
        for c in 0..<8 where c != 4 {
            let in0 = wrap16(Int32(coef[c]) &* Int32(quant[c]))
            if rest == 0 {
                let value = wrap16(in0 << 2)
                ws[c] = value
                ws[c + 8] = value
                ws[c + 16] = value
                ws[c + 24] = value
                continue
            }
            let in1 = wrap16(Int32(coef[c + 8]) &* Int32(quant[c + 8]))
            let in2 = wrap16(Int32(coef[c + 16]) &* Int32(quant[c + 16]))
            let in3 = wrap16(Int32(coef[c + 24]) &* Int32(quant[c + 24]))
            let in5 = wrap16(Int32(coef[c + 40]) &* Int32(quant[c + 40]))
            let in6 = wrap16(Int32(coef[c + 48]) &* Int32(quant[c + 48]))
            let in7 = wrap16(Int32(coef[c + 56]) &* Int32(quant[c + 56]))
            let even = in2 &* 15137 &+ in6 &* -6270
            let tmp10 = (in0 << 14) &+ even
            let tmp12 = (in0 << 14) &- even
            let tmp2 = (in1 &* 20995 &+ in3 &* 7373) &+ (in5 &* -4926 &+ in7 &* -4176)
            let tmp0 = (in1 &* 8697 &+ in3 &* -17799) &+ (in5 &* 11893 &+ in7 &* -1730)
            ws[c] = saturate16((tmp10 &+ tmp2 &+ (1 << 11)) >> 12)
            ws[c + 24] = saturate16((tmp10 &- tmp2 &+ (1 << 11)) >> 12)
            ws[c + 8] = saturate16((tmp12 &+ tmp0 &+ (1 << 11)) >> 12)
            ws[c + 16] = saturate16((tmp12 &- tmp0 &+ (1 << 11)) >> 12)
        }
        var row = out
        var w = ws
        for _ in 0..<4 {
            let even = w[2] &* 15137 &+ w[6] &* -6270
            let tmp10 = (w[0] << 14) &+ even
            let tmp12 = (w[0] << 14) &- even
            let tmp2 = (w[1] &* 20995 &+ w[3] &* 7373) &+ (w[5] &* -4926 &+ w[7] &* -4176)
            let tmp0 = (w[1] &* 8697 &+ w[3] &* -17799) &+ (w[5] &* 11893 &+ w[7] &* -1730)
            row[0] = sample((tmp10 &+ tmp2 &+ (1 << 18)) >> 19)
            row[3] = sample((tmp10 &- tmp2 &+ (1 << 18)) >> 19)
            row[1] = sample((tmp12 &+ tmp0 &+ (1 << 18)) >> 19)
            row[2] = sample((tmp12 &- tmp0 &+ (1 << 18)) >> 19)
            row += stride
            w += 8
        }
    }

    /// 8x8 block to 2x2 samples (`jsimd_idct_2x2_sse2`).
    static func quarter(
        _ coef: UnsafePointer<Int16>, _ quant: UnsafePointer<Int16>, _ out: UnsafeMutablePointer<UInt8>,
        _ stride: Int, _ ws: UnsafeMutablePointer<Int32>
    ) {
        for c in 0..<8 where c == 0 || c & 1 == 1 {
            let in0 = wrap16(Int32(coef[c]) &* Int32(quant[c]))
            let in1 = wrap16(Int32(coef[c + 8]) &* Int32(quant[c + 8]))
            let in3 = wrap16(Int32(coef[c + 24]) &* Int32(quant[c + 24]))
            let in5 = wrap16(Int32(coef[c + 40]) &* Int32(quant[c + 40]))
            let in7 = wrap16(Int32(coef[c + 56]) &* Int32(quant[c + 56]))
            let tmp0 = (in1 &* 29692 &+ in3 &* -10426) &+ (in5 &* 6967 &+ in7 &* -5906)
            let tmp10 = in0 << 15
            let upper = (tmp10 &+ tmp0 &+ (1 << 12)) >> 13
            let lower = (tmp10 &- tmp0 &+ (1 << 12)) >> 13
            // Column 0 stays a 32-bit lane; the others are narrowed with saturation.
            ws[c] = c == 0 ? upper : saturate16(upper)
            ws[c + 8] = c == 0 ? lower : saturate16(lower)
        }
        var row = out
        var w = ws
        for _ in 0..<2 {
            let tmp0 = (w[1] &* 29692 &+ w[3] &* -10426) &+ (w[5] &* 6967 &+ w[7] &* -5906)
            let tmp10 = w[0] << 15
            row[0] = sample(saturate16((tmp10 &+ tmp0 &+ (1 << 19)) >> 20))
            row[1] = sample(saturate16((tmp10 &- tmp0 &+ (1 << 19)) >> 20))
            row += stride
            w += 8
        }
    }

    /// 8x8 block to one sample (`jpeg_idct_1x1`).
    @inline(__always)
    static func single(_ dc: Int16, _ quant: Int16, _ limit: UnsafePointer<UInt8>) -> UInt8 {
        limit[Int((Int32(dc) * Int32(quant) + 4) >> 3) & 1023]
    }
}
