/// Constants of QR code model 2 (ISO/IEC 18004): sizes, block structure, function patterns,
/// and the BCH-protected format and version words.
enum QRSpec {
    /// Error-correction levels in table order.
    static let levelNames: [Character] = ["L", "M", "Q", "H"]

    /// Level index (L, M, Q, H) for the two level bits of the format word.
    static let levelForFormatBits = [1, 0, 3, 2]

    /// Error-correction codewords per block, by level then version - 1.
    static let eccPerBlock: [[UInt8]] = [
        [
            7, 10, 15, 20, 26, 18, 20, 24, 30, 18, 20, 24, 26, 30, 22, 24, 28, 30, 28, 28,
            28, 28, 30, 30, 26, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30,
        ],
        [
            10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26,
            26, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28,
        ],
        [
            13, 22, 18, 26, 18, 24, 18, 22, 20, 24, 28, 26, 24, 20, 30, 24, 28, 28, 26, 30,
            28, 30, 30, 30, 30, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30,
        ],
        [
            17, 28, 22, 16, 22, 28, 26, 26, 24, 28, 24, 28, 22, 24, 24, 30, 28, 28, 26, 28,
            30, 24, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30,
        ],
    ]

    /// Number of error-correction blocks, by level then version - 1.
    static let blockCount: [[UInt8]] = [
        [
            1, 1, 1, 1, 1, 2, 2, 2, 2, 4, 4, 4, 4, 4, 6, 6, 6, 6, 7, 8,
            8, 9, 9, 10, 12, 12, 12, 13, 14, 15, 16, 17, 18, 19, 19, 20, 21, 22, 24, 25,
        ],
        [
            1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10, 10, 11, 13, 14, 16,
            17, 17, 18, 20, 21, 23, 25, 26, 28, 29, 31, 33, 35, 37, 38, 40, 43, 45, 47, 49,
        ],
        [
            1, 1, 2, 2, 4, 4, 6, 6, 8, 8, 8, 10, 12, 16, 12, 17, 16, 18, 21, 20,
            23, 23, 25, 27, 29, 34, 34, 35, 38, 40, 43, 45, 48, 51, 53, 56, 59, 62, 65, 68,
        ],
        [
            1, 1, 2, 4, 4, 4, 5, 6, 8, 8, 11, 11, 16, 16, 18, 16, 19, 21, 25, 25,
            25, 34, 30, 32, 35, 37, 40, 42, 45, 48, 51, 54, 57, 60, 63, 66, 70, 74, 77, 81,
        ],
    ]

    @inline(__always)
    static func size(version: Int) -> Int { 17 + 4 * version }

    /// Version for a module count, or nil when no version has that size.
    static func version(size: Int) -> Int? {
        guard size >= 21, size <= 177, (size - 17) % 4 == 0 else { return nil }
        return (size - 17) / 4
    }

    /// Modules that carry codeword bits (data, error correction, and remainder bits).
    static func rawDataModules(version: Int) -> Int {
        var count = (16 * version + 128) * version + 64
        if version >= 2 {
            let patterns = version / 7 + 2
            count -= (25 * patterns - 10) * patterns - 55
            if version >= 7 { count -= 36 }
        }
        return count
    }

    static func totalCodewords(version: Int) -> Int { rawDataModules(version: version) / 8 }

    static func dataCodewords(version: Int, level: Int) -> Int {
        totalCodewords(version: version)
            - Int(eccPerBlock[level][version - 1]) * Int(blockCount[level][version - 1])
    }

    /// Row and column coordinates of alignment pattern centers.
    ///
    /// `openCVLayout` reproduces the table of the OpenCV encoder, which places the last
    /// coordinate of version 21 at 92 instead of 94. Symbols written by that encoder need it.
    static func alignmentCenters(version: Int, openCVLayout: Bool = false) -> [Int] {
        if version == 1 { return [] }
        let count = version / 7 + 2
        let step = version == 32 ? 26 : (version * 4 + count * 2 + 1) / (count * 2 - 2) * 2
        var centers = [Int](repeating: 6, count: count)
        var position = size(version: version) - 7
        var i = count - 1
        while i >= 1 {
            centers[i] = position
            position -= step
            i -= 1
        }
        if openCVLayout && version == 21 { centers[count - 1] = 92 }
        return centers
    }

    /// Bits of the character count field. `mode` is the 4-bit mode indicator.
    static func characterCountBits(mode: Int, version: Int) -> Int {
        let tier = version <= 9 ? 0 : (version <= 26 ? 1 : 2)
        switch mode {
        case 1: return [10, 12, 14][tier]
        case 2: return [9, 11, 13][tier]
        case 4: return [8, 16, 16][tier]
        case 8: return [8, 10, 12][tier]
        default: return 0
        }
    }

    /// The 32 valid 15-bit format words, mask 0x5412 applied, indexed by level bits << 3 | mask.
    static let formatWords: [Int] = {
        var words = [Int]()
        for data in 0..<32 {
            var rem = data
            for _ in 0..<10 { rem = (rem << 1) ^ ((rem >> 9) * 0x537) }
            words.append(((data << 10) | (rem & 0x3FF)) ^ 0x5412)
        }
        return words
    }()

    /// The 18-bit version words for versions 7 to 40, indexed by version - 7.
    static let versionWords: [Int] = {
        var words = [Int]()
        for version in 7...40 {
            var rem = version
            for _ in 0..<12 { rem = (rem << 1) ^ ((rem >> 11) * 0x1F25) }
            words.append((version << 12) | (rem & 0xFFF))
        }
        return words
    }()

    /// Closest format word within the three bit errors the BCH(15,5) code corrects.
    static func decodeFormat(_ raw: Int) -> (level: Int, mask: Int, distance: Int)? {
        var best = -1
        var bestDistance = 4
        for i in 0..<32 {
            let distance = (formatWords[i] ^ raw).nonzeroBitCount
            if distance < bestDistance {
                bestDistance = distance
                best = i
            }
        }
        if best < 0 { return nil }
        return (levelForFormatBits[best >> 3], best & 7, bestDistance)
    }

    /// Closest version word within the three bit errors the BCH(18,6) code corrects.
    static func decodeVersion(_ raw: Int) -> (version: Int, distance: Int)? {
        var best = -1
        var bestDistance = 4
        for i in 0..<versionWords.count {
            let distance = (versionWords[i] ^ raw).nonzeroBitCount
            if distance < bestDistance {
                bestDistance = distance
                best = i
            }
        }
        if best < 0 { return nil }
        return (best + 7, bestDistance)
    }

    /// One byte per module: 1 where the module belongs to a function pattern or to format or
    /// version information, 0 where it carries a codeword bit.
    static func functionModules(version: Int, openCVLayout: Bool = false) -> [UInt8] {
        let n = size(version: version)
        var map = [UInt8](repeating: 0, count: n * n)
        func fill(_ x0: Int, _ y0: Int, _ w: Int, _ h: Int) {
            for y in y0..<y0 + h {
                for x in x0..<x0 + w { map[y * n + x] = 1 }
            }
        }
        // Finder patterns with separators and format information.
        fill(0, 0, 9, 9)
        fill(n - 8, 0, 8, 9)
        fill(0, n - 8, 9, 8)
        // Timing patterns.
        fill(6, 0, 1, n)
        fill(0, 6, n, 1)
        let centers = alignmentCenters(version: version, openCVLayout: openCVLayout)
        let last = centers.count - 1
        for (i, cx) in centers.enumerated() {
            for (j, cy) in centers.enumerated() {
                if (i == 0 && j == 0) || (i == 0 && j == last) || (i == last && j == 0) { continue }
                fill(cx - 2, cy - 2, 5, 5)
            }
        }
        if version >= 7 {
            fill(n - 11, 0, 3, 6)
            fill(0, n - 11, 6, 3)
        }
        return map
    }

    /// True when mask pattern `mask` inverts the module at column `x`, row `y`.
    @inline(__always)
    static func maskBit(_ mask: Int, _ x: Int, _ y: Int) -> Bool {
        switch mask {
        case 0: return (x + y) % 2 == 0
        case 1: return y % 2 == 0
        case 2: return x % 3 == 0
        case 3: return (x + y) % 3 == 0
        case 4: return (x / 3 + y / 2) % 2 == 0
        case 5: return x * y % 2 + x * y % 3 == 0
        case 6: return (x * y % 2 + x * y % 3) % 2 == 0
        default: return ((x + y) % 2 + x * y % 3) % 2 == 0
        }
    }
}
