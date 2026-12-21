#if canImport(ImageIO) && canImport(CoreGraphics)
import CoreGraphics
import Foundation
import ImageIO

#if canImport(Vision)
import Vision
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif

/// On-device services of Apple platforms, offered to the engine through `Platform.hooks`.
///
/// Everything here runs locally: ImageIO decodes formats the package does not read
/// itself (HEIC, AVIF, lossy WebP), Vision reads printed letters in a spectrogram, and
/// AVFoundation decodes MP3 to PCM. None of them opens a network connection.
public enum ApplePlatform {
    /// Install the hooks. Call once at launch, before any engine call.
    public static func install() {
        var hooks = Platform.hooks
        hooks.decodeImage = { bytes in decodeImage(bytes, index: 0) }
        hooks.decodeFrames = { bytes, maxFrames in decodeFrames(bytes, maxFrames: maxFrames) }
        #if canImport(Vision)
        hooks.recognizeText = { raster in recognizeLine(raster) }
        #endif
        #if canImport(AVFoundation)
        hooks.decodeAudio = { bytes, kind in decodeAudio(bytes, kind: kind) }
        #endif
        Platform.hooks = hooks
    }

    // MARK: - Images

    /// Largest frame the fallback decoder will draw, in pixels.
    static let maxPixels = 120_000_000

    static func imageSource(_ bytes: [UInt8]) -> CGImageSource? {
        let data = Data(bytes) as CFData
        return CGImageSourceCreateWithData(data, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    static func decodeImage(_ bytes: [UInt8], index: Int) -> DecodedImage? {
        guard let source = imageSource(bytes), index < CGImageSourceGetCount(source) else { return nil }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, index, options) else { return nil }
        let name = (CGImageSourceGetType(source) as String?) ?? "public.image"
        return decoded(image, format: formatName(name))
    }

    static func decodeFrames(_ bytes: [UInt8], maxFrames: Int) -> [DecodedImage] {
        guard let source = imageSource(bytes) else { return [] }
        let count = min(CGImageSourceGetCount(source), max(0, maxFrames))
        let name = formatName((CGImageSourceGetType(source) as String?) ?? "public.image")
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        var frames: [DecodedImage] = []
        for index in 0..<count {
            guard let image = CGImageSourceCreateImageAtIndex(source, index, options),
                  let frame = decoded(image, format: name)
            else { break }
            frames.append(frame)
        }
        return frames
    }

    private static func formatName(_ uniformType: String) -> String {
        switch uniformType {
        case "public.heic", "public.heif": return "HEIF"
        case "public.avif": return "AVIF"
        case "org.webmproject.webp", "public.webp": return "WEBP"
        case "public.jpeg": return "JPEG"
        case "public.png": return "PNG"
        case "public.tiff": return "TIFF"
        case "com.compuserve.gif": return "GIF"
        case "com.microsoft.bmp": return "BMP"
        default:
            return uniformType.split(separator: ".").last.map { $0.uppercased() } ?? "IMAGE"
        }
    }

    /// Draw a frame into 8-bit RGB or RGBA without resampling and without color conversion
    /// where the frame's own color space can back a bitmap, so sample values stay as stored.
    private static func decoded(_ image: CGImage, format: String) -> DecodedImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, width * height <= maxPixels else { return nil }
        let hasAlpha: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: hasAlpha = false
        default: hasAlpha = true
        }
        let info: CGImageAlphaInfo = hasAlpha ? .premultipliedLast : .noneSkipLast
        var space = CGColorSpaceCreateDeviceRGB()
        if let own = image.colorSpace, own.model == .rgb, own.supportsOutput {
            space = own
        }
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space, bitmapInfo: info.rawValue)
            else { return false }
            context.interpolationQuality = .none
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        let count = width * height
        if !hasAlpha {
            var rgb = [UInt8](repeating: 0, count: count * 3)
            for i in 0..<count {
                rgb[i * 3] = buffer[i * 4]
                rgb[i * 3 + 1] = buffer[i * 4 + 1]
                rgb[i * 3 + 2] = buffer[i * 4 + 2]
            }
            return DecodedImage(
                format: format, mode: "RGB", width: width, height: height, channels: 3, pixels: rgb,
                bitDepth: image.bitsPerComponent)
        }
        for i in 0..<count {
            let alpha = Int(buffer[i * 4 + 3])
            if alpha > 0 && alpha < 255 {
                for c in 0..<3 {
                    let value = (Int(buffer[i * 4 + c]) * 255 + alpha / 2) / alpha
                    buffer[i * 4 + c] = UInt8(min(255, value))
                }
            }
        }
        return DecodedImage(
            format: format, mode: "RGBA", width: width, height: height, channels: 4, pixels: buffer,
            bitDepth: image.bitsPerComponent)
    }

    // MARK: - Printed text

    #if canImport(Vision)
    /// One line of capital letters, digits, braces, and dashes, or nil when nothing is read.
    static func recognizeLine(_ raster: Raster) -> String? {
        guard raster.width > 0, raster.height > 0 else { return nil }
        let gray: [UInt8] = raster.channels == 1 ? raster.pixels : raster.plane(0)
        guard let provider = CGDataProvider(data: Data(gray) as CFData),
              let image = CGImage(
                width: raster.width, height: raster.height, bitsPerComponent: 8, bitsPerPixel: 8,
                bytesPerRow: raster.width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        let observations = (request.results ?? []).sorted { $0.boundingBox.minX < $1.boundingBox.minX }
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789{}- ")
        let text = observations
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ")
            .uppercased()
            .filter { allowed.contains($0) }
        return text.isEmpty ? nil : text
    }
    #endif

    // MARK: - Audio

    #if canImport(AVFoundation)
    /// Frames kept from a decoded stream; the hunt reads at most this many samples.
    static let maxAudioFrames = 2_000_000

    static func decodeAudio(_ bytes: [UInt8], kind: String) -> PCMAudio? {
        let ext = kind == "flac" ? "flac" : "mp3"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("veilscan-audio-\(UUID().uuidString).\(ext)")
        do {
            try Data(bytes).write(to: url, options: .atomic)
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: url) }
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let channels = Int(format.channelCount)
        let wanted = min(Int(file.length), maxAudioFrames)
        guard channels > 0, wanted > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(wanted))
        else { return nil }
        do {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(wanted))
        } catch {
            return nil
        }
        let frames = Int(buffer.frameLength)
        guard frames > 0, let data = buffer.floatChannelData else { return nil }
        var samples = [Int16](repeating: 0, count: frames * channels)
        for channel in 0..<channels {
            let source = data[channel]
            for frame in 0..<frames {
                let scaled = (source[frame] * 32768).rounded()
                samples[frame * channels + channel] = Int16(max(-32768, min(32767, scaled)))
            }
        }
        return PCMAudio(samples: samples, channels: channels, sampleRate: Int(format.sampleRate.rounded()))
    }
    #endif
}
#endif
