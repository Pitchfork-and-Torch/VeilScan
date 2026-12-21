/// QR code reader for the images the engine produces: a rendered bit plane, the picture itself,
/// or a thresholded spectrogram. Symbols are axis-aligned and dark on light.
public enum QRCodeReader {
    /// One symbol read from an image.
    public struct Symbol: Equatable, Sendable {
        public var text: String
        /// 1 to 40.
        public var version: Int
        /// "L", "M", "Q", or "H".
        public var level: Character
        /// Data mask pattern, 0 to 7.
        public var mask: Int
        public var mirrored: Bool
        /// Codewords repaired by error correction.
        public var correctedCodewords: Int
        /// Bounding box in pixels: left, top, right, bottom.
        public var box: [Double]
    }

    /// Text of every QR symbol read from a grayscale image (row-major, one byte per pixel), in a
    /// stable order: top to bottom, then left to right. Empty when none is read.
    ///
    /// `Platform.hooks.readQRCodes` is asked only when this reader finds nothing.
    public static func decode(gray: [UInt8], width: Int, height: Int) -> [String] {
        let found = symbols(gray: gray, width: width, height: height).map { $0.text }
        if found.isEmpty, width > 0, height > 0, gray.count == width * height, let hook = Platform.hooks.readQRCodes {
            return hook(Raster(width: width, height: height, channels: 1, pixels: gray))
        }
        return found
    }

    /// Text of a symbol given as its module matrix (rows of modules, true = dark), with the
    /// finder patterns at top left, top right, and bottom left, or the mirror image of that.
    /// Nil when the matrix is not a readable symbol.
    public static func decode(matrix: [[Bool]]) -> String? {
        let size = matrix.count
        var modules = [UInt8]()
        modules.reserveCapacity(size * size)
        for row in matrix {
            if row.count != size { return nil }
            for dark in row { modules.append(dark ? 1 : 0) }
        }
        return QRSymbolDecoder.decode(modules: modules, size: size)?.text
    }

    /// Finder patterns seen at a fixed threshold, each as center x, center y, module width, and
    /// module height in pixels. A diagnostic view of the first detection stage.
    public static func finderPatterns(gray: [UInt8], width: Int, height: Int, threshold: Int = 128) -> [[Double]] {
        guard width >= 7, height >= 7, gray.count == width * height else { return [] }
        return QRDetector.findFinders(binarize(gray, width, height, below: threshold)).map { [$0.cx, $0.cy, $0.mx, $0.my] }
    }

    /// Every symbol read by the built-in reader, in the order of `decode`.
    public static func symbols(gray: [UInt8], width: Int, height: Int) -> [Symbol] {
        guard width >= 21, height >= 21, gray.count == width * height else { return [] }

        // Four interleaved counters, so equal neighbors do not wait on one another.
        var counts = [Int](repeating: 0, count: 4 * 256)
        gray.withUnsafeBufferPointer { px in
            counts.withUnsafeMutableBufferPointer { c in
                let n = px.count
                var i = 0
                while i + 4 <= n {
                    c[Int(px[i])] += 1
                    c[256 + Int(px[i + 1])] += 1
                    c[512 + Int(px[i + 2])] += 1
                    c[768 + Int(px[i + 3])] += 1
                    i += 4
                }
                while i < n {
                    c[Int(px[i])] += 1
                    i += 1
                }
            }
        }
        var histogram = [Int](repeating: 0, count: 256)
        for v in 0..<256 { histogram[v] = counts[v] + counts[256 + v] + counts[512 + v] + counts[768 + v] }
        var levels = [Int]()
        for v in 0..<256 where histogram[v] != 0 {
            levels.append(v)
            if levels.count > 2 { break }
        }
        // A flat image holds no symbol.
        if levels.count < 2 { return [] }

        var located = [QRLocatedSymbol]()
        if levels.count == 2 {
            // Two gray values: the split between them is the only thresholding there is.
            located = QRDetector.detect(binarize(gray, width, height, below: levels[1]))
        } else {
            // Most inputs are 0 and 255 with a few blended pixels, so the fixed threshold goes first.
            located = QRDetector.detect(binarize(gray, width, height, below: 128))
            let otsu = otsuThreshold(histogram, total: gray.count)
            var between = 0
            for v in min(otsu, 128)..<max(otsu, 128) { between += histogram[v] }
            if between * 200 > gray.count {
                located += QRDetector.detect(binarize(gray, width, height, below: otsu), known: located)
            }
            if located.isEmpty {
                located = QRDetector.detect(adaptive(gray, width, height, global: otsu))
            }
        }

        located.sort { a, b in
            if a.y0 != b.y0 { return a.y0 < b.y0 }
            return a.x0 < b.x0
        }
        return located.map { item in
            Symbol(
                text: item.symbol.text, version: item.symbol.version,
                level: QRSpec.levelNames[item.symbol.level], mask: item.symbol.mask,
                mirrored: item.symbol.mirrored, correctedCodewords: item.symbol.correctedCodewords,
                box: [item.x0, item.y0, item.x1, item.y1])
        }
    }

    /// Dark where the gray value is below `threshold`.
    static func binarize(_ gray: [UInt8], _ width: Int, _ height: Int, below threshold: Int) -> QRBitmap {
        var dark = [UInt8](repeating: 0, count: gray.count)
        let t = UInt8(clamping: threshold)
        gray.withUnsafeBufferPointer { src in
            dark.withUnsafeMutableBufferPointer { dst in
                for i in 0..<src.count { dst[i] = src[i] < t ? 1 : 0 }
            }
        }
        return QRBitmap(width: width, height: height, dark: dark)
    }

    /// Otsu's threshold: values below the result form the dark class.
    static func otsuThreshold(_ histogram: [Int], total: Int) -> Int {
        var sumAll = 0.0
        for v in 0..<256 { sumAll += Double(v * histogram[v]) }
        var countLow = 0
        var sumLow = 0.0
        var best = 128
        var bestVariance = -1.0
        for v in 0..<255 {
            countLow += histogram[v]
            if countLow == 0 { continue }
            let countHigh = total - countLow
            if countHigh == 0 { break }
            sumLow += Double(v * histogram[v])
            let meanLow = sumLow / Double(countLow)
            let meanHigh = (sumAll - sumLow) / Double(countHigh)
            let variance = Double(countLow) * Double(countHigh) * (meanLow - meanHigh) * (meanLow - meanHigh)
            if variance > bestVariance {
                bestVariance = variance
                best = v + 1
            }
        }
        return best
    }

    /// Local threshold for uneven lighting: a pixel is dark when it is clearly below the mean of
    /// a window around it. Where the window is flat the global threshold decides, so the
    /// inside of a large dark module stays dark.
    static func adaptive(_ gray: [UInt8], _ width: Int, _ height: Int, global: Int) -> QRBitmap {
        let radius = max(7, min(width, height) / 16)
        let margin = 6
        var dark = [UInt8](repeating: 0, count: gray.count)
        var columnSums = [Int](repeating: 0, count: width)
        gray.withUnsafeBufferPointer { src in
            dark.withUnsafeMutableBufferPointer { dst in
                var top = 0
                var bottom = -1
                for y in 0..<height {
                    let wantTop = max(0, y - radius)
                    let wantBottom = min(height - 1, y + radius)
                    while bottom < wantBottom {
                        bottom += 1
                        let row = bottom * width
                        for x in 0..<width { columnSums[x] += Int(src[row + x]) }
                    }
                    while top < wantTop {
                        let row = top * width
                        for x in 0..<width { columnSums[x] -= Int(src[row + x]) }
                        top += 1
                    }
                    let rows = wantBottom - wantTop + 1
                    var left = 0
                    var right = -1
                    var sum = 0
                    let row = y * width
                    for x in 0..<width {
                        let wantLeft = max(0, x - radius)
                        let wantRight = min(width - 1, x + radius)
                        while right < wantRight {
                            right += 1
                            sum += columnSums[right]
                        }
                        while left < wantLeft {
                            sum -= columnSums[left]
                            left += 1
                        }
                        let count = rows * (wantRight - wantLeft + 1)
                        let scaled = Int(src[row + x]) * count
                        if scaled + margin * count < sum {
                            dst[row + x] = 1
                        } else if scaled - margin * count <= sum && Int(src[row + x]) < global {
                            dst[row + x] = 1
                        }
                    }
                }
            }
        }
        return QRBitmap(width: width, height: height, dark: dark)
    }
}
