import AppKit
import CoreGraphics
import Foundation

struct LoadedFile: Sendable {
    var data: Data
    var raster: Raster?
    var exactPNG: Bool
}

@MainActor
enum ImageBytes {
    static func load(url: URL, readPixels: Bool) throws -> LoadedFile {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        if let size = values.fileSize, size > 512 * 1024 * 1024 {
            throw HideError.fail("This file is larger than 512 MB.")
        }
        let data = try Data(contentsOf: url)
        guard readPixels else {
            return LoadedFile(data: data, raster: nil, exactPNG: false)
        }
        let bytes = [UInt8](data)
        if bytes.starts(with: PngImage.signature) {
            if let raster = try? PngImage.raster(from: bytes) {
                return LoadedFile(data: data, raster: raster, exactPNG: true)
            }
        }
        let raster = try rasterize(url)
        return LoadedFile(data: data, raster: raster, exactPNG: false)
    }

    static func preview(_ raster: Raster) -> NSImage? {
        let width = raster.width
        let height = raster.height
        guard width > 0, height > 0, raster.rgb.count == width * height * 3 else { return nil }
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for pixel in 0..<(width * height) {
            rgba[pixel * 4] = raster.rgb[pixel * 3]
            rgba[pixel * 4 + 1] = raster.rgb[pixel * 3 + 1]
            rgba[pixel * 4 + 2] = raster.rgb[pixel * 3 + 2]
        }
        let payload = Data(rgba) as CFData
        guard let provider = CGDataProvider(data: payload),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            return nil
        }
        return NSImage(cgImage: image, size: NSSize(width: width, height: height))
    }

    private static func rasterize(_ url: URL) throws -> Raster {
        guard let image = NSImage(contentsOf: url) else {
            throw HideError.fail("Could not read the image pixels.")
        }
        var proposed = NSRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else {
            throw HideError.fail("Could not read the image pixels.")
        }
        let width = cg.width
        let height = cg.height
        guard width > 0, height > 0, width <= 20_000, height <= 20_000, height <= 40_000_000 / max(width, 1) else {
            throw HideError.fail("This image is too large.")
        }
        let row = width * 4
        var buffer = [UInt8](repeating: 0, count: height * row)
        let info = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drew = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                    data: raw.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: row,
                    space: space,
                    bitmapInfo: info
                  ) else {
                return false
            }
            context.interpolationQuality = .none
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else {
            throw HideError.fail("Could not read the image pixels.")
        }
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for pixel in 0..<(width * height) {
            rgb[pixel * 3] = buffer[pixel * 4]
            rgb[pixel * 3 + 1] = buffer[pixel * 4 + 1]
            rgb[pixel * 3 + 2] = buffer[pixel * 4 + 2]
        }
        return Raster(width: width, height: height, rgb: rgb)
    }
}
