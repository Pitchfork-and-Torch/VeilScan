/// WebP reader. The container walk follows libwebp's demuxer, and the pixels follow
/// Pillow's `WebPImageFile`: the canvas after the animation decoder, RGB when every
/// sample is opaque and RGBA otherwise.
public enum WebP {
    public static func isWebP(_ data: [UInt8]) -> Bool {
        guard data.count >= 16,
              data.starts(withBytes: Array("RIFF".utf8)),
              data.hasBytes(Array("WEBP".utf8), at: 8)
        else { return false }
        return data.hasBytes(Array("VP8 ".utf8), at: 12)
            || data.hasBytes(Array("VP8X".utf8), at: 12)
            || data.hasBytes(Array("VP8L".utf8), at: 12)
    }

    /// The EXIF and XMP chunks the way libwebp's demuxer hands them out.
    static func metadata(_ data: [UInt8]) -> (exif: [UInt8]?, xmp: [UInt8]?) {
        guard let file = try? WebPFile(data) else { return (nil, nil) }
        return (file.exif, file.xmp)
    }

    public static func declaredSize(_ data: [UInt8]) -> (width: Int, height: Int)? {
        guard let file = try? WebPFile(data) else { return nil }
        return (file.width, file.height)
    }

    public static func decode(_ data: [UInt8], maxPixels: Int? = nil) throws -> DecodedImage {
        let reader: WebPReader
        do {
            reader = try WebPReader(data)
        } catch let failure as OpenFailure {
            throw failure.error
        }
        try PillowLimits.pixelCap(width: reader.width, height: reader.height, maxPixels: maxPixels)
        do {
            return try reader.frame(0)
        } catch {
            throw ImageDecodeError("failed to decode next frame in WebP file")
        }
    }
}

/// One parsed WebP file: canvas, frames, and the metadata chunks Pillow copies into `im.info`.
final class WebPFile {
    struct Frame {
        var x: Int
        var y: Int
        var width: Int
        var height: Int
        var duration: Int
        var disposeBackground: Bool
        var blend: Bool
        var payload: [UInt8]
        var alpha: [UInt8]?
        var lossless: Bool
    }

    let width: Int
    let height: Int
    let frames: [Frame]
    let exif: [UInt8]?
    let xmp: [UInt8]?

    init(_ data: [UInt8]) throws {
        guard WebP.isWebP(data) else { throw OpenFailure.notIdentified }
        if let size = WebPFile.headerSize(data) {
            try PillowLimits.bombCheck(width: size.width, height: size.height)
        }
        guard data.count >= 20 else { throw OpenFailure.message("could not create decoder object") }
        let riffSize = data.u32le(4)
        guard riffSize >= 12, riffSize <= Int(UInt32.max) - 8 - 1 else {
            throw OpenFailure.message("could not create decoder object")
        }
        let riffEnd = riffSize + 8
        guard data.count >= riffEnd else { throw OpenFailure.message("could not create decoder object") }
        let bytes = Array(data[0..<riffEnd])

        var frames: [Frame] = []
        var exif: [UInt8]?
        var xmp: [UInt8]?
        var canvasW = 0
        var canvasH = 0

        let first = String(decoding: bytes[12..<16], as: UTF8.self)
        if first == "VP8 " || first == "VP8L" {
            guard let frame = WebPFile.stillFrame(bytes, at: 12) else {
                throw OpenFailure.message("could not create decoder object")
            }
            canvasW = frame.width
            canvasH = frame.height
            frames = [frame]
        } else if first == "VP8X" {
            let parsed = try WebPFile.extended(bytes)
            canvasW = parsed.width
            canvasH = parsed.height
            frames = parsed.frames
            exif = parsed.exif
            xmp = parsed.xmp
        } else {
            throw OpenFailure.notIdentified
        }
        guard canvasW > 0, canvasH > 0, !frames.isEmpty else {
            throw OpenFailure.message("could not create decoder object")
        }
        // AnimDecoder asks WebPGetFeatures before it demuxes.
        guard WebPFile.featuresOK(bytes) else {
            throw OpenFailure.message("could not create decoder object")
        }
        width = canvasW
        height = canvasH
        self.frames = frames
        self.exif = exif
        self.xmp = xmp
    }

    /// Pillow `_get_size`: the canvas from the first 30 bytes, or nil when those bytes are short.
    static func headerSize(_ data: [UInt8]) -> (width: Int, height: Int)? {
        guard data.count >= 16 else { return nil }
        if data.hasBytes(Array("VP8 ".utf8), at: 12) {
            guard data.count >= 30, data[23] == 0x9D, data[24] == 0x01, data[25] == 0x2A else { return nil }
            return (data.u16le(26) & 0x3FFF, data.u16le(28) & 0x3FFF)
        }
        if data.hasBytes(Array("VP8X".utf8), at: 12) {
            guard data.count >= 30 else { return nil }
            let w = Int(data[24]) | Int(data[25]) << 8 | Int(data[26]) << 16
            let h = Int(data[27]) | Int(data[28]) << 8 | Int(data[29]) << 16
            return (w + 1, h + 1)
        }
        if data.hasBytes(Array("VP8L".utf8), at: 12) {
            guard data.count >= 25, data[20] == 0x2F else { return nil }
            let bits = data.u32le(21)
            return ((bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1)
        }
        return nil
    }

    private static func featuresOK(_ bytes: [UInt8]) -> Bool {
        // A still file must name a readable VP8 or VP8L header. An animation only needs the VP8X canvas.
        if bytes.hasBytes(Array("VP8X".utf8), at: 12), bytes.count >= 21, bytes[20] & 0x02 != 0 {
            return true
        }
        var pos = 12
        if bytes.hasBytes(Array("VP8X".utf8), at: 12) {
            guard bytes.count >= 20 else { return false }
            let size = bytes.u32le(16)
            pos = 20 + size + (size & 1)
        }
        while pos + 8 <= bytes.count {
            let tag = String(decoding: bytes[pos..<(pos + 4)], as: UTF8.self)
            let size = bytes.u32le(pos + 4)
            if tag == "ALPH" {
                pos += 8 + size + (size & 1)
                continue
            }
            if tag == "VP8L" {
                let start = pos + 8
                guard start < bytes.count else { return false }
                return WebPLossless.info(Array(bytes[start..<min(bytes.count, start + size)])) != nil
            }
            if tag == "VP8 " {
                let start = pos + 8
                return vp8Info(bytes, at: start, size: size) != nil
            }
            if tag == "ANMF" { return true }
            pos += 8 + size + (size & 1)
        }
        return false
    }

    private static func stillFrame(_ bytes: [UInt8], at pos: Int) -> Frame? {
        guard pos + 8 <= bytes.count else { return nil }
        let tag = String(decoding: bytes[pos..<(pos + 4)], as: UTF8.self)
        let size = bytes.u32le(pos + 4)
        let padded = size + (size & 1)
        guard pos + 8 + padded <= bytes.count || pos + 8 + size <= bytes.count else { return nil }
        let end = min(bytes.count, pos + 8 + size)
        let payload = Array(bytes[(pos + 8)..<end])
        if tag == "VP8L", let info = WebPLossless.info(payload) {
            return Frame(
                x: 0, y: 0, width: info.width, height: info.height, duration: 0,
                disposeBackground: false, blend: false, payload: payload, alpha: nil, lossless: true)
        }
        if tag == "VP8 ", let info = vp8Info(bytes, at: pos + 8, size: size) {
            return Frame(
                x: 0, y: 0, width: info.width, height: info.height, duration: 0,
                disposeBackground: false, blend: false, payload: payload, alpha: nil, lossless: false)
        }
        return nil
    }

    private static func vp8Info(_ bytes: [UInt8], at start: Int, size: Int) -> (width: Int, height: Int)? {
        guard size >= 10, start + 10 <= bytes.count else { return nil }
        // Key frame, start code, then the 14-bit size.
        guard bytes[start] & 1 == 0 else { return nil }
        guard bytes[start + 3] == 0x9D, bytes[start + 4] == 0x01, bytes[start + 5] == 0x2A else { return nil }
        let width = (Int(bytes[start + 6]) | Int(bytes[start + 7]) << 8) & 0x3FFF
        let height = (Int(bytes[start + 8]) | Int(bytes[start + 9]) << 8) & 0x3FFF
        guard width > 0, height > 0 else { return nil }
        return (width, height)
    }

    private static func extended(_ bytes: [UInt8]) throws -> (
        width: Int, height: Int, frames: [Frame], exif: [UInt8]?, xmp: [UInt8]?
    ) {
        guard bytes.count >= 30 else { throw OpenFailure.message("could not create decoder object") }
        let vp8xSize = bytes.u32le(16)
        guard vp8xSize >= 10 else { throw OpenFailure.message("could not create decoder object") }
        let flags = Int(bytes[20])
        guard flags & ~0x3E == 0 else { throw OpenFailure.message("could not create decoder object") }
        let width = 1 + (Int(bytes[24]) | Int(bytes[25]) << 8 | Int(bytes[26]) << 16)
        let height = 1 + (Int(bytes[27]) | Int(bytes[28]) << 8 | Int(bytes[29]) << 16)
        guard width * height < 1 << 32 else { throw OpenFailure.message("could not create decoder object") }
        let animation = flags & 0x02 != 0
        var pos = 20 + vp8xSize + (vp8xSize & 1)
        var frames: [Frame] = []
        var exif: [UInt8]?
        var xmp: [UInt8]?
        var sawAnim = false
        var sawImage = false

        while pos + 8 <= bytes.count {
            let tag = String(decoding: bytes[pos..<(pos + 4)], as: UTF8.self)
            let size = bytes.u32le(pos + 4)
            let padded = size + (size & 1)
            guard size <= Int(UInt32.max) - 8 - 1 else {
                throw OpenFailure.message("could not create decoder object")
            }
            if pos + 8 + padded > bytes.count {
                throw OpenFailure.message("could not create decoder object")
            }
            let payloadStart = pos + 8
            switch tag {
            case "VP8X":
                throw OpenFailure.message("could not create decoder object")
            case "ANIM":
                guard animation, !sawAnim, size >= 6 else {
                    throw OpenFailure.message("could not create decoder object")
                }
                sawAnim = true
            case "ANMF":
                guard animation, sawAnim, size >= 16 else {
                    throw OpenFailure.message("could not create decoder object")
                }
                let frame = try animationFrame(bytes, at: payloadStart, size: size, canvasW: width, canvasH: height)
                frames.append(frame)
            case "ALPH", "VP8 ", "VP8L":
                guard !animation, !sawImage else {
                    throw OpenFailure.message("could not create decoder object")
                }
                let frame = try stillExtended(bytes, at: pos, canvasW: width, canvasH: height, alphaFlag: flags & 0x10 != 0)
                frames.append(frame)
                sawImage = true
                // stillExtended consumes ALPH plus the image chunk.
                pos = frameEnd(bytes, from: pos)
                continue
            case "EXIF":
                if flags & 0x08 != 0, exif == nil {
                    exif = Array(bytes[payloadStart..<(payloadStart + size)])
                }
            case "XMP ":
                if flags & 0x04 != 0, xmp == nil {
                    xmp = Array(bytes[payloadStart..<(payloadStart + size)])
                }
            default:
                break
            }
            pos += 8 + padded
        }
        guard !frames.isEmpty else { throw OpenFailure.message("could not create decoder object") }
        if !animation {
            let frame = frames[0]
            guard frame.x == 0, frame.y == 0, frame.width == width, frame.height == height else {
                throw OpenFailure.message("could not create decoder object")
            }
        }
        return (width, height, frames, exif, xmp)
    }

    /// Byte offset just past the still image, including a leading ALPH chunk.
    private static func frameEnd(_ bytes: [UInt8], from pos: Int) -> Int {
        var at = pos
        while at + 8 <= bytes.count {
            let tag = String(decoding: bytes[at..<(at + 4)], as: UTF8.self)
            let size = bytes.u32le(at + 4)
            at += 8 + size + (size & 1)
            if tag == "VP8 " || tag == "VP8L" { return at }
            if tag != "ALPH" { return at }
        }
        return bytes.count
    }

    private static func stillExtended(
        _ bytes: [UInt8], at pos: Int, canvasW: Int, canvasH: Int, alphaFlag: Bool
    ) throws -> Frame {
        var at = pos
        var alpha: [UInt8]?
        if bytes.hasBytes(Array("ALPH".utf8), at: at) {
            guard alphaFlag else { throw OpenFailure.message("could not create decoder object") }
            let size = bytes.u32le(at + 4)
            alpha = Array(bytes[(at + 8)..<(at + 8 + size)])
            at += 8 + size + (size & 1)
        }
        guard var frame = stillFrame(bytes, at: at) else {
            throw OpenFailure.message("could not create decoder object")
        }
        if bytes.hasBytes(Array("VP8L".utf8), at: at), alpha != nil {
            throw OpenFailure.message("could not create decoder object")
        }
        if let alpha { frame.alpha = alpha }
        guard frame.width == canvasW, frame.height == canvasH else {
            throw OpenFailure.message("could not create decoder object")
        }
        return frame
    }

    private static func animationFrame(
        _ bytes: [UInt8], at start: Int, size: Int, canvasW: Int, canvasH: Int
    ) throws -> Frame {
        func u24(_ i: Int) -> Int {
            Int(bytes[start + i]) | Int(bytes[start + i + 1]) << 8 | Int(bytes[start + i + 2]) << 16
        }
        let x = 2 * u24(0)
        let y = 2 * u24(3)
        let width = 1 + u24(6)
        let height = 1 + u24(9)
        let duration = u24(12)
        let bits = bytes[start + 15]
        guard width * height < 1 << 32 else { throw OpenFailure.message("could not create decoder object") }
        guard x >= 0, y >= 0, x + width <= canvasW, y + height <= canvasH else {
            throw OpenFailure.message("could not create decoder object")
        }
        var at = start + 16
        let end = start + size
        var alpha: [UInt8]?
        var image: Frame?
        while at + 8 <= end {
            let tag = String(decoding: bytes[at..<(at + 4)], as: UTF8.self)
            let chunk = bytes.u32le(at + 4)
            let padded = chunk + (chunk & 1)
            guard at + 8 + padded <= end + (size & 1) else {
                throw OpenFailure.message("could not create decoder object")
            }
            if tag == "ALPH", alpha == nil, image == nil {
                alpha = Array(bytes[(at + 8)..<min(end, at + 8 + chunk)])
            } else if tag == "VP8 " || tag == "VP8L" {
                guard image == nil, let frame = stillFrame(bytes, at: at) else {
                    throw OpenFailure.message("could not create decoder object")
                }
                if tag == "VP8L", alpha != nil {
                    throw OpenFailure.message("could not create decoder object")
                }
                image = frame
            } else if image != nil {
                break
            }
            at += 8 + padded
        }
        guard var frame = image, frame.width == width, frame.height == height else {
            throw OpenFailure.message("could not create decoder object")
        }
        if let alpha { frame.alpha = alpha }
        frame.x = x
        frame.y = y
        frame.duration = duration
        frame.disposeBackground = bits & 1 != 0
        frame.blend = bits & 2 == 0
        return frame
    }
}

/// Decodes and composites WebP frames the way Pillow's animation decoder does.
final class WebPReader {
    let file: WebPFile
    var width: Int { file.width }
    var height: Int { file.height }
    var count: Int { file.frames.count }

    private var canvas: [UInt8]
    private var loaded = -1
    private var previous: WebPFile.Frame?
    private var previousWasKey = false

    init(_ data: [UInt8]) throws {
        file = try WebPFile(data)
        canvas = [UInt8](repeating: 0, count: file.width * file.height * 4)
    }

    func frame(_ index: Int) throws -> DecodedImage {
        guard index >= 0, index < file.frames.count else {
            throw ImageDecodeError("failed to decode next frame in WebP file")
        }
        if index < loaded {
            canvas = [UInt8](repeating: 0, count: file.width * file.height * 4)
            loaded = -1
            previous = nil
            previousWasKey = false
        }
        while loaded < index {
            try advance()
        }
        return imageFromCanvas()
    }

    private func advance() throws {
        let index = loaded + 1
        let frame = file.frames[index]
        let key = isKey(frame, number: index + 1)
        if key {
            if frame.width != width || frame.height != height {
                clear(frame)
            }
        } else if let previous, previous.disposeBackground {
            clear(previous)
        }
        var under: [UInt8] = []
        if !key, frame.blend {
            under = copyRect(frame)
        }
        let pixels = try decodeFrame(frame)
        blit(pixels, frame: frame)
        if index > 0, frame.blend, !key, let previous {
            if !previous.disposeBackground {
                blend(frame, under: under, full: true)
            } else {
                blend(frame, under: under, full: false, previous: previous)
            }
        }
        previous = frame
        previousWasKey = key
        loaded = index
    }

    private func isKey(_ frame: WebPFile.Frame, number: Int) -> Bool {
        if number == 1 { return true }
        let opaque = !hasAlpha(frame)
        if opaque || !frame.blend {
            if frame.width == width && frame.height == height && frame.x == 0 && frame.y == 0 { return true }
        }
        guard let previous else { return false }
        if previous.disposeBackground {
            let full = previous.width == width && previous.height == height && previous.x == 0 && previous.y == 0
            return full || previousWasKey
        }
        return false
    }

    private func hasAlpha(_ frame: WebPFile.Frame) -> Bool {
        if frame.alpha != nil { return true }
        if let info = WebPLossless.info(frame.payload) { return info.alpha }
        return false
    }

    private func decodeFrame(_ frame: WebPFile.Frame) throws -> [UInt8] {
        if frame.lossless {
            let decoded = try WebPLossless.decode(frame.payload)
            guard decoded.width == frame.width, decoded.height == frame.height else {
                throw WebPLossless.Failure()
            }
            return rgbaBytes(decoded.argb)
        }
        let decoded = try WebPLossy.decode(frame.payload)
        guard decoded.width == frame.width, decoded.height == frame.height else {
            throw WebPLossless.Failure()
        }
        var pixels = decoded.rgba
        if let alpha = frame.alpha {
            try applyAlpha(&pixels, alpha: alpha, width: frame.width, height: frame.height)
        }
        return pixels
    }

    private func applyAlpha(_ pixels: inout [UInt8], alpha: [UInt8], width: Int, height: Int) throws {
        guard !alpha.isEmpty else { throw WebPLossless.Failure() }
        let method = alpha[0] & 3
        let filter = Int((alpha[0] >> 2) & 3)
        let reserved = (alpha[0] >> 6) & 3
        guard method <= 1, filter <= 3, reserved == 0 else { throw WebPLossless.Failure() }
        let body = Array(alpha.dropFirst())
        var plane: [UInt8]
        if method == 1 {
            // The alpha plane is a VP8L image whose green channel is the alpha sample.
            let decoded = try WebPLossless.decode(body)
            guard decoded.width == width, decoded.height == height else { throw WebPLossless.Failure() }
            plane = decoded.argb.map { UInt8(($0 >> 8) & 0xFF) }
        } else {
            guard body.count >= width * height else { throw WebPLossless.Failure() }
            plane = Array(body.prefix(width * height))
        }
        unfilter(&plane, width: width, height: height, filter: filter)
        for i in 0..<(width * height) { pixels[i * 4 + 3] = plane[i] }
    }

    /// Spatial undo of the ALPH filter. The first row of every filter is undone left to right.
    private func unfilter(_ plane: inout [UInt8], width: Int, height: Int, filter: Int) {
        guard filter != 0 else { return }
        var prev = [UInt8](repeating: 0, count: width)
        for y in 0..<height {
            var left: UInt8 = 0
            var topLeft: UInt8 = 0
            for x in 0..<width {
                let i = y * width + x
                let pred: UInt8
                if y == 0 {
                    pred = x == 0 ? 0 : left
                } else if filter == 1 {
                    pred = x == 0 ? prev[0] : left
                } else if filter == 2 {
                    pred = prev[x]
                } else if x == 0 {
                    pred = prev[0]
                } else {
                    let grad = Int(left) + Int(prev[x]) - Int(topLeft)
                    pred = UInt8(max(0, min(255, grad)))
                }
                let value = plane[i] &+ pred
                if y > 0 { topLeft = prev[x] }
                plane[i] = value
                left = value
            }
            prev = Array(plane[(y * width)..<((y + 1) * width)])
        }
    }

    private func rgbaBytes(_ argb: [UInt32]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: argb.count * 4)
        for i in 0..<argb.count {
            let pixel = argb[i]
            out[i * 4] = UInt8((pixel >> 16) & 0xFF)
            out[i * 4 + 1] = UInt8((pixel >> 8) & 0xFF)
            out[i * 4 + 2] = UInt8(pixel & 0xFF)
            out[i * 4 + 3] = UInt8((pixel >> 24) & 0xFF)
        }
        return out
    }

    private func imageFromCanvas() -> DecodedImage {
        var opaque = true
        var i = 3
        while i < canvas.count {
            if canvas[i] != 255 { opaque = false; break }
            i += 4
        }
        // An animation keeps RGBA when any frame carries alpha, even if this canvas is opaque.
        if file.frames.count > 1, file.frames.contains(where: { hasAlpha($0) }) { opaque = false }
        if opaque {
            var rgb = [UInt8](repeating: 0, count: width * height * 3)
            for p in 0..<(width * height) {
                rgb[p * 3] = canvas[p * 4]
                rgb[p * 3 + 1] = canvas[p * 4 + 1]
                rgb[p * 3 + 2] = canvas[p * 4 + 2]
            }
            return DecodedImage(format: "WEBP", mode: "RGB", width: width, height: height, channels: 3, pixels: rgb)
        }
        return DecodedImage(format: "WEBP", mode: "RGBA", width: width, height: height, channels: 4, pixels: canvas)
    }

    private func clear(_ frame: WebPFile.Frame) {
        for y in 0..<frame.height {
            let row = ((frame.y + y) * width + frame.x) * 4
            for x in 0..<(frame.width * 4) { canvas[row + x] = 0 }
        }
    }

    private func copyRect(_ frame: WebPFile.Frame) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: frame.width * frame.height * 4)
        for y in 0..<frame.height {
            let src = ((frame.y + y) * width + frame.x) * 4
            let dst = y * frame.width * 4
            for x in 0..<(frame.width * 4) { out[dst + x] = canvas[src + x] }
        }
        return out
    }

    private func blit(_ pixels: [UInt8], frame: WebPFile.Frame) {
        for y in 0..<frame.height {
            let dst = ((frame.y + y) * width + frame.x) * 4
            let src = y * frame.width * 4
            for x in 0..<(frame.width * 4) { canvas[dst + x] = pixels[src + x] }
        }
    }

    private func blend(_ frame: WebPFile.Frame, under: [UInt8], full: Bool, previous: WebPFile.Frame? = nil) {
        for y in 0..<frame.height {
            let canvasY = frame.y + y
            if full {
                blendRow(canvasY: canvasY, x0: frame.x, count: frame.width, frame: frame, under: under, row: y)
            } else if let previous {
                let ranges = blendRanges(frame, previous, canvasY: canvasY)
                if ranges.0.1 > 0 {
                    blendRow(canvasY: canvasY, x0: ranges.0.0, count: ranges.0.1, frame: frame, under: under, row: y)
                }
                if ranges.1.1 > 0 {
                    blendRow(canvasY: canvasY, x0: ranges.1.0, count: ranges.1.1, frame: frame, under: under, row: y)
                }
            }
        }
    }

    private func blendRanges(
        _ src: WebPFile.Frame, _ dst: WebPFile.Frame, canvasY: Int
    ) -> ((Int, Int), (Int, Int)) {
        let srcMax = src.x + src.width
        let dstMaxX = dst.x + dst.width
        let dstMaxY = dst.y + dst.height
        if canvasY < dst.y || canvasY >= dstMaxY || src.x >= dstMaxX || srcMax <= dst.x {
            return ((src.x, src.width), (0, 0))
        }
        var left1 = (0, 0)
        var left2 = (0, 0)
        if src.x < dst.x { left1 = (src.x, dst.x - src.x) }
        if srcMax > dstMaxX { left2 = (dstMaxX, srcMax - dstMaxX) }
        return (left1, left2)
    }

    private func blendRow(canvasY: Int, x0: Int, count: Int, frame: WebPFile.Frame, under: [UInt8], row: Int) {
        for i in 0..<count {
            let x = x0 + i
            let dst = (canvasY * width + x) * 4
            let srcA = canvas[dst + 3]
            if srcA == 255 { continue }
            let underX = x - frame.x
            let src = (row * frame.width + underX) * 4
            if srcA == 0 {
                canvas[dst] = under[src]
                canvas[dst + 1] = under[src + 1]
                canvas[dst + 2] = under[src + 2]
                canvas[dst + 3] = under[src + 3]
                continue
            }
            let dstA = under[src + 3]
            let dstFactor = (Int(dstA) * (256 - Int(srcA))) >> 8
            let blendA = Int(srcA) + dstFactor
            let scale = (1 << 24) / blendA
            for c in 0..<3 {
                let blended = Int(canvas[dst + c]) * Int(srcA) + Int(under[src + c]) * dstFactor
                canvas[dst + c] = UInt8((blended * scale) >> 24)
            }
            canvas[dst + 3] = UInt8(blendA)
        }
    }
}
