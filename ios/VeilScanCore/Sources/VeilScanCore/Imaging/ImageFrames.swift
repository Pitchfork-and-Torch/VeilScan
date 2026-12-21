/// The frames of an image file, each as Pillow holds it after `seek(index)`.
///
/// A still image has one frame. Frames of an animation are composited, so ask for them in
/// increasing order; going back starts again from the first frame.
public final class ImageFrames {
    private enum Source {
        case still(DecodedImage)
        /// A file that opens but whose pixels do not load.
        case broken(ImageDecodeError)
        case gif(GIFReader)
        case png(PNGReader)
        case tiff(TIFFReader)
        case webp(WebPReader)
    }

    private let source: Source
    public let count: Int

    public init(_ data: [UInt8]) throws {
        if GIF.isGIF(data) {
            let reader = try GIFReader(data)
            do {
                count = try reader.frameCount()
            } catch let failure as GIFFailure {
                throw failure.error
            }
            source = .gif(reader)
        } else if PNG.isPNG(data) {
            do {
                let reader = try PNGReader(data)
                try PillowLimits.bombCheck(width: reader.width, height: reader.height)
                count = reader.frames
                source = .png(reader)
            } catch let failure as PNGFailure {
                throw APNG.openError(failure)
            }
        } else if WebP.isWebP(data) {
            do {
                let reader = try WebPReader(data)
                try PillowLimits.bombCheck(width: reader.width, height: reader.height)
                count = reader.count
                source = .webp(reader)
            } catch let failure as OpenFailure {
                throw failure.error
            }
        } else if TIFF.isTIFF(data) {
            do {
                let reader = try TIFFReader(data)
                try PillowLimits.bombCheck(width: reader.width, height: reader.height)
                count = try reader.frameCount()
                source = .tiff(reader)
            } catch let failure as OpenFailure {
                throw failure.error
            }
        } else {
            do {
                source = .still(try ImageCodec.decode(data))
            } catch let error as ImageDecodeError {
                // Pillow opens such a file and fails on the first load.
                guard ImageCodec.declaredSize(data) != nil else { throw error }
                source = .broken(error)
            }
            count = 1
        }
    }

    public func frame(at index: Int) throws -> DecodedImage {
        switch source {
        case .still(let image):
            guard index == 0 else { throw ImageDecodeError("attempt to seek outside sequence") }
            return image
        case .broken(let error):
            throw error
        case .gif(let reader):
            do {
                try reader.seek(index)
            } catch let failure as GIFFailure {
                throw failure.error
            }
            return try reader.load()
        case .tiff(let reader):
            do {
                try reader.seek(index)
                return try reader.load()
            } catch let failure as OpenFailure {
                throw failure.error
            }
        case .webp(let reader):
            do {
                return try reader.frame(index)
            } catch {
                throw ImageDecodeError("failed to decode next frame in WebP file")
            }
        case .png(let reader):
            do {
                try reader.seek(index)
                return try reader.image()
            } catch let failure as PNGFailure {
                throw failure.error
            }
        }
    }
}
