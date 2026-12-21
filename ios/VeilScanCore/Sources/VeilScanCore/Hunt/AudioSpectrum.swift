import Foundation

// Port of the spectrogram side of `veilscan.hunt.audio`: frame magnitudes, tone bytes,
// the exact-bin QR crop, and the letter still.

/// Real FFT of 256 points. The butterflies, their order, and the twiddle factors follow the
/// pocketfft radix-4 plan NumPy uses for this length, so the output is the same to the bit.
struct RealFFT256 {
    static let length = 256
    static let shared = RealFFT256()

    // Twiddles of the passes with ido 64, 16, and 4. The pass with ido 1 has none.
    private let tw64: [Double]
    private let tw16: [Double]
    private let tw4: [Double]

    private init() {
        let n = RealFFT256.length
        let ang = Double.pi / 1024.0
        func calc(_ x0: Int) -> (Double, Double) {
            var x = x0 << 3
            if x < 4 * n {
                if x < 2 * n {
                    if x < n { return (cos(Double(x) * ang), sin(Double(x) * ang)) }
                    return (sin(Double(2 * n - x) * ang), cos(Double(2 * n - x) * ang))
                }
                x -= 2 * n
                if x < n { return (-sin(Double(x) * ang), cos(Double(x) * ang)) }
                return (-cos(Double(2 * n - x) * ang), sin(Double(2 * n - x) * ang))
            }
            x = 8 * n - x
            if x < 2 * n {
                if x < n { return (cos(Double(x) * ang), -sin(Double(x) * ang)) }
                return (sin(Double(2 * n - x) * ang), -cos(Double(2 * n - x) * ang))
            }
            x -= 2 * n
            if x < n { return (-sin(Double(x) * ang), -cos(Double(x) * ang)) }
            return (-cos(Double(2 * n - x) * ang), -sin(Double(2 * n - x) * ang))
        }
        var v1: [(Double, Double)] = [(1, 0)]
        for i in 1..<16 { v1.append(calc(i)) }
        var v2: [(Double, Double)] = [(1, 0)]
        for i in 1..<9 { v2.append(calc(i * 16)) }
        func twid(_ idx: Int) -> (Double, Double) {
            let x1 = v1[idx & 15]
            let x2 = v2[idx >> 4]
            return (x1.0 * x2.0 - x1.1 * x2.1, x1.0 * x2.1 + x1.1 * x2.0)
        }
        func table(l1: Int, ido: Int) -> [Double] {
            var tw = [Double](repeating: 0, count: 3 * (ido - 1))
            for j in 1..<4 {
                var i = 1
                while i <= (ido - 1) / 2 {
                    let w = twid(j * l1 * i)
                    tw[(j - 1) * (ido - 1) + 2 * i - 2] = w.0
                    tw[(j - 1) * (ido - 1) + 2 * i - 1] = w.1
                    i += 1
                }
            }
            return tw
        }
        tw64 = table(l1: 1, ido: 64)
        tw16 = table(l1: 4, ido: 16)
        tw4 = table(l1: 16, ido: 4)
    }

    private static func radf4(
        ido: Int, l1: Int, cc: UnsafePointer<Double>, ch: UnsafeMutablePointer<Double>, wa: UnsafePointer<Double>?
    ) {
        let hsqt2 = 0.707106781186547524400844362104849
        for k in 0..<l1 {
            let c0 = cc[ido * k]
            let c1 = cc[ido * (k + l1)]
            let c2 = cc[ido * (k + l1 * 2)]
            let c3 = cc[ido * (k + l1 * 3)]
            let tr1 = c3 + c1
            ch[ido * (2 + 4 * k)] = c3 - c1
            let tr2 = c0 + c2
            ch[ido - 1 + ido * (1 + 4 * k)] = c0 - c2
            ch[ido * (4 * k)] = tr2 + tr1
            ch[ido - 1 + ido * (3 + 4 * k)] = tr2 - tr1
        }
        if ido & 1 == 0 {
            for k in 0..<l1 {
                let c0 = cc[ido - 1 + ido * k]
                let c1 = cc[ido - 1 + ido * (k + l1)]
                let c2 = cc[ido - 1 + ido * (k + l1 * 2)]
                let c3 = cc[ido - 1 + ido * (k + l1 * 3)]
                let ti1 = -hsqt2 * (c1 + c3)
                let tr1 = hsqt2 * (c1 - c3)
                ch[ido - 1 + ido * (4 * k)] = c0 + tr1
                ch[ido - 1 + ido * (2 + 4 * k)] = c0 - tr1
                ch[ido * (3 + 4 * k)] = ti1 + c2
                ch[ido * (1 + 4 * k)] = ti1 - c2
            }
        }
        guard ido > 2, let wa else { return }
        for k in 0..<l1 {
            var i = 2
            while i < ido {
                let ic = ido - i
                let w0r = wa[i - 2], w0i = wa[i - 1]
                let w1r = wa[i - 2 + (ido - 1)], w1i = wa[i - 1 + (ido - 1)]
                let w2r = wa[i - 2 + 2 * (ido - 1)], w2i = wa[i - 1 + 2 * (ido - 1)]
                let a1 = cc[i - 1 + ido * (k + l1)], b1 = cc[i + ido * (k + l1)]
                let a2 = cc[i - 1 + ido * (k + l1 * 2)], b2 = cc[i + ido * (k + l1 * 2)]
                let a3 = cc[i - 1 + ido * (k + l1 * 3)], b3 = cc[i + ido * (k + l1 * 3)]
                let cr2 = w0r * a1 + w0i * b1
                let ci2 = w0r * b1 - w0i * a1
                let cr3 = w1r * a2 + w1i * b2
                let ci3 = w1r * b2 - w1i * a2
                let cr4 = w2r * a3 + w2i * b3
                let ci4 = w2r * b3 - w2i * a3
                let tr1 = cr4 + cr2
                let tr4 = cr4 - cr2
                let ti1 = ci2 + ci4
                let ti4 = ci2 - ci4
                let a0 = cc[i - 1 + ido * k], b0 = cc[i + ido * k]
                let tr2 = a0 + cr3
                let tr3 = a0 - cr3
                let ti2 = b0 + ci3
                let ti3 = b0 - ci3
                ch[i - 1 + ido * (4 * k)] = tr2 + tr1
                ch[ic - 1 + ido * (3 + 4 * k)] = tr2 - tr1
                ch[i + ido * (4 * k)] = ti1 + ti2
                ch[ic + ido * (3 + 4 * k)] = ti1 - ti2
                ch[i - 1 + ido * (2 + 4 * k)] = tr3 + ti4
                ch[ic - 1 + ido * (1 + 4 * k)] = tr3 - ti4
                ch[i + ido * (2 + 4 * k)] = tr4 + ti3
                ch[ic + ido * (1 + 4 * k)] = tr4 - ti3
                i += 2
            }
        }
    }

    /// In-place transform to the half-complex layout r0, r1, i1, ..., r127, i127, r128.
    /// `scratch` holds 256 values.
    func forward(_ c: UnsafeMutablePointer<Double>, scratch: UnsafeMutablePointer<Double>) {
        tw4.withUnsafeBufferPointer { w4 in
            tw16.withUnsafeBufferPointer { w16 in
                tw64.withUnsafeBufferPointer { w64 in
                    RealFFT256.radf4(ido: 1, l1: 64, cc: c, ch: scratch, wa: nil)
                    RealFFT256.radf4(ido: 4, l1: 16, cc: scratch, ch: c, wa: w4.baseAddress)
                    RealFFT256.radf4(ido: 16, l1: 4, cc: c, ch: scratch, wa: w16.baseAddress)
                    RealFFT256.radf4(ido: 64, l1: 1, cc: scratch, ch: c, wa: w64.baseAddress)
                }
            }
        }
    }
}

/// Magnitudes of consecutive 256-sample frames, 129 bins per frame.
struct FrameMagnitudes {
    static let bins = 129
    var frames: Int
    /// `values[frame * 129 + bin]`.
    var values: [Double]

    @inline(__always)
    func at(bin: Int, frame: Int) -> Double {
        values[frame * FrameMagnitudes.bins + bin]
    }
}

enum AudioSpectrum {
    static let toneMagic: [UInt8] = Array("VSPEC1".utf8)
    static let toneBin0 = 16
    static let nperseg = 256

    /// |re + i im| with the scaling NumPy applies to a contiguous complex array.
    @inline(__always)
    private static func magnitude(_ re: Double, _ im: Double) -> Double {
        let a = abs(re)
        let b = abs(im)
        let larger = a > b ? a : b
        let smaller = a > b ? b : a
        if larger == 0 || larger == .infinity { return larger }
        let ratio = smaller / larger
        return (1.0).addingProduct(ratio, ratio).squareRoot() * larger
    }

    /// `_frame_mag` with 256-sample frames and a rectangular window. Nil for no samples.
    static func frameMagnitudes(_ samples: [Double]) -> FrameMagnitudes? {
        let n = nperseg
        if samples.isEmpty { return nil }
        let frames = max(1, samples.count / n)
        let bins = FrameMagnitudes.bins
        var values = [Double](repeating: 0, count: frames * bins)
        var work = [Double](repeating: 0, count: n)
        var scratch = [Double](repeating: 0, count: n)
        let fft = RealFFT256.shared
        samples.withUnsafeBufferPointer { src in
            values.withUnsafeMutableBufferPointer { out in
                work.withUnsafeMutableBufferPointer { c in
                    scratch.withUnsafeMutableBufferPointer { ch in
                        for f in 0..<frames {
                            let base = f * n
                            let have = min(n, src.count - base)
                            for i in 0..<have { c[i] = src[base + i] }
                            if have < n {
                                for i in have..<n { c[i] = 0 }
                            }
                            fft.forward(c.baseAddress!, scratch: ch.baseAddress!)
                            let o = f * bins
                            out[o] = magnitude(c[0], 0)
                            for k in 1..<(n / 2) {
                                out[o + k] = magnitude(c[2 * k - 1], c[2 * k])
                            }
                            out[o + n / 2] = magnitude(c[n - 1], 0)
                        }
                    }
                }
            }
        }
        return FrameMagnitudes(frames: frames, values: values)
    }

    /// `_extract_tone`: bytes spelled by eight exact-bin tones per frame, after the VSPEC1 header.
    static func extractTone(_ mag: FrameMagnitudes?) -> [UInt8]? {
        guard let mag else { return nil }
        var peak = 0.0
        for f in 0..<mag.frames {
            for i in 0..<8 {
                let v = mag.at(bin: toneBin0 + i, frame: f)
                if v > peak { peak = v }
            }
        }
        if peak <= 0 { return nil }
        var raw = [UInt8](repeating: 0, count: mag.frames)
        for f in 0..<mag.frames {
            var colMax = mag.at(bin: toneBin0, frame: f)
            for i in 1..<8 {
                let v = mag.at(bin: toneBin0 + i, frame: f)
                if v > colMax { colMax = v }
            }
            if colMax < 0.25 * peak { continue }
            let thr = 0.45 * colMax
            var byte: UInt8 = 0
            for i in 0..<8 where mag.at(bin: toneBin0 + i, frame: f) >= thr {
                byte |= 1 << UInt8(7 - i)
            }
            raw[f] = byte
        }
        let idx = raw.find(toneMagic)
        if idx < 0 { return nil }
        var payload: [UInt8] = []
        var i = idx + toneMagic.count
        while i < raw.count && raw[i] != 0 && payload.count < 512 {
            payload.append(raw[i])
            i += 1
        }
        return payload
    }

    /// `np.percentile(values, 99)` with the default linear method.
    static func percentile99(_ values: inout [Double]) -> Double {
        let n = values.count
        values.sort()
        let virtual = Double(n - 1) * (99.0 / 100.0)
        if virtual >= Double(n - 1) { return values[n - 1] }
        let prev = Int(virtual.rounded(.down))
        let t = virtual - Double(prev)
        let a = values[prev]
        let b = values[prev + 1]
        let diff = b - a
        return t >= 0.5 ? b - diff * (1 - t) : a + diff * t
    }

    /// The dark-on-white crop `_extract_qr` hands to the QR reader, rows from bin 1 upward.
    static func qrCrop(_ mag: FrameMagnitudes?) -> Raster? {
        guard let mag else { return nil }
        let rows = FrameMagnitudes.bins - 2
        let frames = mag.frames
        var band = [Double](repeating: 0, count: rows * frames)
        var top = 0.0
        for f in 0..<frames {
            for r in 0..<rows {
                let v = mag.at(bin: r + 1, frame: f)
                band[f * rows + r] = v
                if v > top { top = v }
            }
        }
        if top <= 0 { return nil }
        let ref = percentile99(&band)
        if ref <= 0 { return nil }
        var ink = [Bool](repeating: false, count: rows * frames)
        var y0 = Int.max, y1 = -1, x0 = Int.max, x1 = -1
        for f in 0..<frames {
            var colMax = mag.at(bin: 1, frame: f)
            for r in 1..<rows {
                let v = mag.at(bin: r + 1, frame: f)
                if v > colMax { colMax = v }
            }
            if colMax < 0.2 * ref { continue }
            let thr = 0.45 * colMax
            for r in 0..<rows where mag.at(bin: r + 1, frame: f) >= thr {
                ink[r * frames + f] = true
                if r < y0 { y0 = r }
                if r > y1 { y1 = r }
                if f < x0 { x0 = f }
                if f > x1 { x1 = f }
            }
        }
        if y1 < 0 { return nil }
        let top0 = max(y0 - 4, 0)
        let bottom = min(y1 + 5, rows)
        let left = max(x0 - 4, 0)
        let right = min(x1 + 5, frames)
        let h = bottom - top0
        let w = right - left
        if min(h, w) < 17 { return nil }
        var pixels = [UInt8](repeating: 255, count: w * h)
        for y in 0..<h {
            for x in 0..<w where ink[(top0 + y) * frames + left + x] {
                pixels[y * w + x] = 0
            }
        }
        return Raster(width: w, height: h, channels: 1, pixels: pixels)
    }

    /// Each pixel repeated `scale` times along both axes.
    static func upscaled(_ image: Raster, by scale: Int, invert: Bool = false) -> Raster {
        let w = image.width
        let h = image.height
        let ow = w * scale
        var out = [UInt8](repeating: 0, count: ow * h * scale)
        image.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for y in 0..<h {
                    let row = y * scale * ow
                    var o = row
                    for x in 0..<w {
                        let v = invert ? 255 - src[y * w + x] : src[y * w + x]
                        for _ in 0..<scale {
                            dst[o] = v
                            o += 1
                        }
                    }
                    for k in 1..<scale {
                        let target = row + k * ow
                        for x in 0..<ow { dst[target + x] = dst[row + x] }
                    }
                }
            }
        }
        return Raster(width: ow, height: h * scale, channels: 1, pixels: out)
    }

    /// `_decode_qr_texts`: the first text of each polarity and scale, in order, without repeats.
    static func decodeQRTexts(_ image: Raster) -> [String] {
        if min(image.width, image.height) < 16 { return [] }
        var found: [String] = []
        var seen = Set<String>()
        for invert in [false, true] {
            for scale in [4, 8, 2] {
                let im = upscaled(image, by: scale, invert: invert)
                guard let value = QRCodeReader.decode(gray: im.pixels, width: im.width, height: im.height).first
                else { continue }
                if !value.isEmpty && seen.insert(value).inserted { found.append(value) }
            }
        }
        return found
    }

    /// `_extract_qr`.
    static func extractQR(_ mag: FrameMagnitudes?) -> [String] {
        guard let crop = qrCrop(mag) else { return [] }
        return decodeQRTexts(crop)
    }

    /// `spectrogram_u8`: log magnitude, DC dropped, low frequency at the bottom. 128 rows.
    static func spectrogramU8(_ mag: FrameMagnitudes?) -> Raster? {
        guard let mag else { return nil }
        let rows = FrameMagnitudes.bins - 1
        let frames = mag.frames
        var view = [Double](repeating: 0, count: rows * frames)
        var lo = Double.infinity
        for f in 0..<frames {
            for r in 0..<rows {
                let v = log1p(mag.at(bin: r + 1, frame: f))
                view[r * frames + f] = v
                if v < lo { lo = v }
            }
        }
        var peak = 0.0
        for i in 0..<view.count {
            view[i] -= lo
            if view[i] > peak { peak = view[i] }
        }
        if peak == 0 { peak = 1.0 }
        var pixels = [UInt8](repeating: 0, count: rows * frames)
        for r in 0..<rows {
            let src = (rows - 1 - r) * frames
            for f in 0..<frames {
                let v = view[src + f] / peak * 255.0
                pixels[r * frames + f] = UInt8(min(max(v, 0), 255))
            }
        }
        return Raster(width: frames, height: rows, channels: 1, pixels: pixels)
    }

    /// The image `_ocr_line` hands to the recognizer: hard-thresholded ink, four times
    /// larger, on a white margin of 20 pixels. Nil when the still has no ink.
    static func ocrImage(_ mag: FrameMagnitudes?) -> Raster? {
        guard let u8 = spectrogramU8(mag), !u8.pixels.isEmpty else { return nil }
        let w = u8.width
        let h = u8.height
        var y0 = Int.max, y1 = -1, x0 = Int.max, x1 = -1
        for y in 0..<h {
            for x in 0..<w where u8.pixels[y * w + x] >= 64 {
                if y < y0 { y0 = y }
                if y > y1 { y1 = y }
                if x < x0 { x0 = x }
                if x > x1 { x1 = x }
            }
        }
        if y1 < 0 { return nil }
        let top = max(y0 - 2, 0)
        let bottom = min(y1 + 3, h)
        let left = max(x0 - 2, 0)
        let right = min(x1 + 3, w)
        let ch = bottom - top
        let cw = right - left
        var dark = [UInt8](repeating: 255, count: cw * ch)
        for y in 0..<ch {
            for x in 0..<cw where u8.pixels[(top + y) * w + left + x] >= 64 {
                dark[y * cw + x] = 0
            }
        }
        let big = upscaled(Raster(width: cw, height: ch, channels: 1, pixels: dark), by: 4)
        let pw = big.width + 40
        let ph = big.height + 40
        var padded = [UInt8](repeating: 255, count: pw * ph)
        for y in 0..<big.height {
            let src = y * big.width
            let dst = (y + 20) * pw + 20
            for x in 0..<big.width { padded[dst + x] = big.pixels[src + x] }
        }
        return Raster(width: pw, height: ph, channels: 1, pixels: padded)
    }
}
