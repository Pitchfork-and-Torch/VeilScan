/// Later frames and pages: GIF, APNG, animated WEBP, and multi-page TIFF.
///
/// The first frame is what the pixel passes already read. This yields the rest,
/// under a frame cap and a pixel cap, as decoded arrays.
/// Port of `veilscan.hunt.frames`.
public enum HuntFrames {
    public static let kinds: Set<String> = ["gif", "png", "webp", "tiff"]

    public struct Frame: Sendable {
        /// 1-based.
        public var number: Int
        public var index: Raster?
        public var rgba: Raster
    }

    public struct FrameRead: Sendable {
        public var count = 0
        /// Why later frames were not read.
        public var skipped: String?
        public init() {}
    }

    static func openBytes(_ data: [UInt8], kind: String) -> [UInt8] {
        kind == "png" ? HuntImage.pngPixelCopy(data, frames: true) : data
    }

    public static func frameCount(_ data: [UInt8], kind: String) -> Int {
        if !kinds.contains(kind) { return 1 }
        if kind == "png" {
            let head = min(data.count, 4096)
            if data.find(Array("acTL".utf8), from: 0, to: head) < 0 { return 1 }
        }
        do {
            return try ImageFrames(openBytes(data, kind: kind)).count
        } catch {
            return 1
        }
    }

    /// True when a later frame keeps exact sample values.
    public static func losslessFrames(_ data: [UInt8], kind: String) -> Bool {
        // GIF frames come back composited over earlier ones, and WEBP animation
        // frames are blended, so bit-level content is not preserved.
        kind == "png" || kind == "tiff"
    }

    /// Frames 2..N that differ from every earlier frame.
    public static func iterFrames(
        _ data: [UInt8], kind: String, maxFrames: Int, maxPixels: Int, state: inout FrameRead
    ) -> [Frame] {
        let reader: ImageFrames
        let total: Int
        do {
            reader = try ImageFrames(openBytes(data, kind: kind))
            total = reader.count
        } catch {
            return []
        }
        state.count = total
        if total < 2 { return [] }
        var seen = Set<String>()
        var spent = 0
        var out: [Frame] = []
        for i in 0..<total {
            if i >= maxFrames {
                state.skipped = "frame cap \(maxFrames) of \(total) frames"
                return out
            }
            let image: DecodedImage
            do {
                image = try reader.frame(at: i)
            } catch {
                state.skipped = "frame \(i + 1) of \(total) did not decode"
                return out
            }
            let width = image.width
            let height = image.height
            let pixels = HuntImage.area(width, height)
            if pixels > maxPixels || spent + pixels > maxPixels {
                state.skipped = "frame pixel cap \(maxPixels) reached at frame \(i + 1) of \(total)"
                return out
            }
            spent += pixels
            let (index, rgba, _) = HuntImage.imageArrays(image)
            let arr = index ?? rgba
            let digest = SHA256.hex(arr.pixels)
            if !seen.insert(digest).inserted { continue }
            if i == 0 { continue }
            out.append(Frame(number: i + 1, index: index, rgba: rgba))
        }
        return out
    }
}