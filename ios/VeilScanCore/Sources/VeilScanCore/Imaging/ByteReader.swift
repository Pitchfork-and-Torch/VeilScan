/// A file position over a byte array with Python `read` semantics: a read past the end comes back short.
struct ByteReader {
    let data: [UInt8]
    var pos: Int

    init(_ data: [UInt8], at pos: Int = 0) {
        self.data = data
        self.pos = pos
    }

    var atEnd: Bool { pos >= data.count }

    mutating func read(_ n: Int) -> [UInt8] {
        if n <= 0 || pos >= data.count { return [] }
        let end = min(data.count, pos + n)
        let out = Array(data[pos..<end])
        pos = end
        return out
    }

    /// One byte, or nil at the end of the file.
    mutating func byte() -> UInt8? {
        if pos < 0 || pos >= data.count { return nil }
        pos += 1
        return data[pos - 1]
    }

    mutating func skip(_ n: Int) {
        pos = min(data.count, pos + max(0, n))
    }
}

/// Why a file was refused at open time, the way `Image.open` sorts failures.
enum OpenFailure: Error {
    /// The plugin did not accept the file; `Image.open` reports "cannot identify image file".
    case notIdentified
    /// The plugin raised an error that `Image.open` passes through with this text.
    case message(String)

    var error: ImageDecodeError {
        switch self {
        case .notIdentified: return ImageDecodeError("cannot identify image file")
        case .message(let text): return ImageDecodeError(text)
        }
    }
}

enum PillowLimits {
    /// `Image.MAX_IMAGE_PIXELS`. Twice this is where `Image.open` raises instead of warning.
    static let maxImagePixels = 89_478_485

    /// `Image._decompression_bomb_check`: the error text when the size is over twice the limit.
    static func bombMessage(width: Int, height: Int) -> String? {
        let (pixels, overflow) = max(1, width).multipliedReportingOverflow(by: max(1, height))
        if overflow || pixels > 2 * maxImagePixels {
            let shown = overflow ? "more than \(Int.max)" : "\(pixels)"
            return "Image size (\(shown) pixels) exceeds limit of \(2 * maxImagePixels) pixels, "
                + "could be decompression bomb DOS attack."
        }
        return nil
    }

    static func bombCheck(width: Int, height: Int) throws {
        if let text = bombMessage(width: width, height: height) { throw ImageDecodeError(text) }
    }

    static func pixelCap(width: Int, height: Int, maxPixels: Int?) throws {
        guard let cap = maxPixels else { return }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        if overflow || pixels > cap {
            throw ImageDecodeError("image size \(width)x\(height) is over the pixel limit")
        }
    }
}
