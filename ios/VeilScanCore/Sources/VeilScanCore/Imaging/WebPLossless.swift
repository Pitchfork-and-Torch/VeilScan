/// VP8L lossless decoder. Bits are read least-significant bit first, the way libwebp reads them.
enum WebPLossless {
    struct Failure: Error {}

    /// Raw VP8L bytes, starting at the 0x2f signature.
    static func decode(_ data: [UInt8]) throws -> (width: Int, height: Int, argb: [UInt32]) {
        var reader = BitReader(data)
        guard reader.read(8) == 0x2F else { throw Failure() }
        let width = reader.read(14) + 1
        let height = reader.read(14) + 1
        _ = reader.read(1)
        guard reader.read(3) == 0, !reader.eos else { throw Failure() }
        var decoder = Decoder(reader: reader)
        let pixels = try decoder.decodeStream(width: width, height: height, level0: true)
        return (width, height, pixels)
    }

    static func info(_ data: [UInt8]) -> (width: Int, height: Int, alpha: Bool)? {
        guard data.count >= 5, data[0] == 0x2F else { return nil }
        let bits = UInt32(data[1]) | UInt32(data[2]) << 8 | UInt32(data[3]) << 16 | UInt32(data[4]) << 24
        guard bits >> 29 == 0 else { return nil }
        return (Int(bits & 0x3FFF) + 1, Int((bits >> 14) & 0x3FFF) + 1, ((bits >> 28) & 1) != 0)
    }
}

private struct BitReader {
    let data: [UInt8]
    var pos = 0
    var bitPos = 0
    var val: UInt64 = 0
    var eos = false

    init(_ data: [UInt8]) {
        self.data = data
        let n = min(data.count, 8)
        var value: UInt64 = 0
        for i in 0..<n { value |= UInt64(data[i]) << (8 * i) }
        val = value
        pos = n
    }

    mutating func fill() {
        while bitPos >= 8 && pos < data.count {
            val >>= 8
            val |= UInt64(data[pos]) << 56
            pos += 1
            bitPos -= 8
        }
        if bitPos > 64 && pos == data.count {
            eos = true
            bitPos = 0
        }
    }

    mutating func read(_ n: Int) -> Int {
        if eos || n > 24 {
            eos = true
            bitPos = 0
            return 0
        }
        let mask = n == 0 ? 0 : (1 << n) - 1
        let out = Int((val >> UInt64(bitPos)) & UInt64(mask))
        bitPos += n
        fill()
        return out
    }

    mutating func bit() -> Int { read(1) }

    var atEnd: Bool { eos || (bitPos > 64 && pos == data.count) }
}

private struct HuffTree {
    /// A tree with one symbol returns it without reading bits.
    var only: Int = -1
    /// `maps[len][code]` is the symbol, or -1. Codes are stored least-significant bit first.
    var maps: [[Int]] = Array(repeating: [], count: 16)

    static func build(_ lengths: [Int], alphabet: Int) throws -> HuffTree {
        var count = [Int](repeating: 0, count: 16)
        for symbol in 0..<alphabet {
            let len = lengths[symbol]
            if len < 0 || len > 15 { throw WebPLossless.Failure() }
            count[len] += 1
        }
        if count[0] == alphabet { throw WebPLossless.Failure() }
        var used = 0
        for len in 1...15 {
            if count[len] > (1 << len) { throw WebPLossless.Failure() }
            used += count[len]
        }
        var tree = HuffTree()
        if used == 1 {
            for symbol in 0..<alphabet where lengths[symbol] > 0 {
                tree.only = symbol
                return tree
            }
        }
        // Same fullness check as libwebp: an incomplete or overfull tree is rejected.
        var open = 1
        var nodes = 1
        for len in 1...15 {
            open <<= 1
            nodes += open
            open -= count[len]
            if open < 0 { throw WebPLossless.Failure() }
        }
        if nodes != 2 * used - 1 { throw WebPLossless.Failure() }

        var next = [Int](repeating: 0, count: 16)
        var code = 0
        for bits in 1...15 {
            code = (code + count[bits - 1]) << 1
            next[bits] = code
        }
        for len in 1...15 where count[len] > 0 {
            tree.maps[len] = [Int](repeating: -1, count: 1 << len)
        }
        for symbol in 0..<alphabet {
            let len = lengths[symbol]
            if len == 0 { continue }
            let canonical = next[len]
            next[len] += 1
            var reversed = 0
            var value = canonical
            for _ in 0..<len {
                reversed = (reversed << 1) | (value & 1)
                value >>= 1
            }
            tree.maps[len][reversed] = symbol
        }
        return tree
    }

    func read(_ reader: inout BitReader) throws -> Int {
        if only >= 0 { return only }
        var code = 0
        for len in 1...15 {
            code |= reader.bit() << (len - 1)
            if reader.atEnd { throw WebPLossless.Failure() }
            let map = maps[len]
            if !map.isEmpty {
                let symbol = map[code]
                if symbol >= 0 { return symbol }
            }
        }
        throw WebPLossless.Failure()
    }
}

private struct HuffGroup {
    var green: HuffTree
    var red: HuffTree
    var blue: HuffTree
    var alpha: HuffTree
    var dist: HuffTree
}

private struct Transform {
    var type: Int
    var bits: Int
    var xsize: Int
    var ysize: Int
    var data: [UInt32]
}

private struct Decoder {
    var reader: BitReader
    var transforms: [Transform] = []
    var seen = 0

    init(reader: BitReader) { self.reader = reader }

    mutating func decodeStream(width: Int, height: Int, level0: Bool) throws -> [UInt32] {
        var xsize = width
        let ysize = height
        if level0 {
            while reader.read(1) == 1 {
                if reader.eos { throw WebPLossless.Failure() }
                try readTransform(xsize: &xsize, ysize: ysize)
            }
        }
        var cacheBits = 0
        if reader.read(1) == 1 {
            cacheBits = reader.read(4)
            if cacheBits < 1 || cacheBits > 11 { throw WebPLossless.Failure() }
        }
        let groups = try readHuffmanGroups(xsize: xsize, ysize: ysize, cacheBits: cacheBits, level0: level0)
        let cacheSize = cacheBits > 0 ? 1 << cacheBits : 0
        var cache = [UInt32](repeating: 0, count: cacheSize)
        let pixels = try decodePixels(
            width: xsize, height: ysize, groups: groups.groups, meta: groups.meta,
            metaBits: groups.metaBits, cache: &cache, cacheSize: cacheSize)
        if !level0 { return pixels }
        return try applyTransforms(pixels, width: xsize, height: ysize)
    }

    mutating func readTransform(xsize: inout Int, ysize: Int) throws {
        let type = reader.read(2)
        if seen & (1 << type) != 0 { throw WebPLossless.Failure() }
        seen |= 1 << type
        if transforms.count >= 4 { throw WebPLossless.Failure() }
        var transform = Transform(type: type, bits: 0, xsize: xsize, ysize: ysize, data: [])
        switch type {
        case 0, 1:
            transform.bits = 2 + reader.read(3)
            let tw = subsample(xsize, transform.bits)
            let th = subsample(ysize, transform.bits)
            transform.data = try decodeStream(width: tw, height: th, level0: false)
        case 3:
            let colors = reader.read(8) + 1
            let bits = colors > 16 ? 0 : colors > 4 ? 1 : colors > 2 ? 2 : 3
            transform.bits = bits
            xsize = subsample(transform.xsize, bits)
            let palette = try decodeStream(width: colors, height: 1, level0: false)
            transform.data = expandPalette(palette, colors: colors, bits: bits)
        case 2:
            break
        default:
            throw WebPLossless.Failure()
        }
        transforms.append(transform)
    }

    mutating func readHuffmanGroups(
        xsize: Int, ysize: Int, cacheBits: Int, level0: Bool
    ) throws -> (groups: [HuffGroup], meta: [Int], metaBits: Int) {
        var meta: [Int] = []
        var metaBits = 0
        var groupCount = 1
        if level0 && reader.read(1) == 1 {
            metaBits = 2 + reader.read(3)
            let mw = subsample(xsize, metaBits)
            let mh = subsample(ysize, metaBits)
            let image = try decodeStream(width: mw, height: mh, level0: false)
            var maxGroup = 1
            meta = image.map { pixel in
                let group = Int((pixel >> 8) & 0xFFFF)
                if group >= maxGroup { maxGroup = group + 1 }
                return group
            }
            if maxGroup > 200 || maxGroup > meta.count {
                var mapping = [Int](repeating: -1, count: maxGroup)
                var next = 0
                for i in 0..<meta.count {
                    if mapping[meta[i]] < 0 {
                        mapping[meta[i]] = next
                        next += 1
                    }
                    meta[i] = mapping[meta[i]]
                }
                groupCount = next
            } else {
                groupCount = maxGroup
            }
            if groupCount == 1 {
                meta = []
                metaBits = 0
            }
        }
        if reader.eos { throw WebPLossless.Failure() }
        let greenAlphabet = 256 + 24 + (cacheBits > 0 ? 1 << cacheBits : 0)
        var groups: [HuffGroup] = []
        groups.reserveCapacity(groupCount)
        for _ in 0..<groupCount {
            let green = try readTree(alphabet: greenAlphabet)
            let red = try readTree(alphabet: 256)
            let blue = try readTree(alphabet: 256)
            let alpha = try readTree(alphabet: 256)
            let dist = try readTree(alphabet: 40)
            groups.append(HuffGroup(green: green, red: red, blue: blue, alpha: alpha, dist: dist))
        }
        return (groups, meta, metaBits)
    }

    mutating func readTree(alphabet: Int) throws -> HuffTree {
        // Simple codes may name a symbol up to 255 even when the alphabet is smaller.
        let span = max(alphabet, 256)
        var lengths = [Int](repeating: 0, count: span)
        if reader.read(1) == 1 {
            let symbols = reader.read(1) + 1
            let firstBits = reader.read(1) == 0 ? 1 : 8
            let first = reader.read(firstBits)
            if first >= span { throw WebPLossless.Failure() }
            lengths[first] = 1
            if symbols == 2 {
                let second = reader.read(8)
                if second >= span { throw WebPLossless.Failure() }
                lengths[second] = 1
            }
        } else {
            let order = [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]
            var codeLengths = [Int](repeating: 0, count: 19)
            let coded = reader.read(4) + 4
            if coded > 19 { throw WebPLossless.Failure() }
            for i in 0..<coded { codeLengths[order[i]] = reader.read(3) }
            let lengthTree = try HuffTree.build(codeLengths, alphabet: 19)
            var maxSymbol = alphabet
            if reader.read(1) == 1 {
                let bits = 2 + 2 * reader.read(3)
                maxSymbol = 2 + reader.read(bits)
                if maxSymbol > alphabet { throw WebPLossless.Failure() }
            }
            var symbol = 0
            var previous = 8
            while !reader.eos && symbol < alphabet {
                if maxSymbol == 0 { break }
                maxSymbol -= 1
                let code = try lengthTree.read(&reader)
                if code < 16 {
                    lengths[symbol] = code
                    symbol += 1
                    if code != 0 { previous = code }
                } else {
                    let slot = code - 16
                    let extra = [2, 3, 7][slot]
                    let offset = [3, 3, 11][slot]
                    let repeatCount = reader.read(extra) + offset
                    if symbol + repeatCount > alphabet { throw WebPLossless.Failure() }
                    let value = code == 16 ? previous : 0
                    for _ in 0..<repeatCount {
                        lengths[symbol] = value
                        symbol += 1
                    }
                }
            }
            if reader.eos { throw WebPLossless.Failure() }
        }
        if reader.eos { throw WebPLossless.Failure() }
        return try HuffTree.build(lengths, alphabet: alphabet)
    }

    mutating func decodePixels(
        width: Int, height: Int, groups: [HuffGroup], meta: [Int], metaBits: Int,
        cache: inout [UInt32], cacheSize: Int
    ) throws -> [UInt32] {
        let total = width * height
        var pixels = [UInt32](repeating: 0, count: total)
        var index = 0
        var lastCached = 0
        let metaWidth = metaBits == 0 ? 0 : subsample(width, metaBits)
        while index < total {
            if reader.eos { throw WebPLossless.Failure() }
            let x = index % width
            let y = index / width
            let group: HuffGroup
            var blockEnd = total
            if metaBits == 0 {
                group = groups[0]
            } else {
                let tile = meta[(y >> metaBits) * metaWidth + (x >> metaBits)]
                if tile < 0 || tile >= groups.count { throw WebPLossless.Failure() }
                group = groups[tile]
                var tileX = (x >> metaBits) + 1
                while tileX < metaWidth && meta[(y >> metaBits) * metaWidth + tileX] == tile {
                    tileX += 1
                }
                let colEnd = min(width, tileX << metaBits)
                blockEnd = min(total, index + (colEnd - x))
            }
            while index < blockEnd {
                let code = try group.green.read(&reader)
                if code < 256 {
                    let red = try group.red.read(&reader)
                    let blue = try group.blue.read(&reader)
                    let alpha = try group.alpha.read(&reader)
                    if reader.atEnd { throw WebPLossless.Failure() }
                    pixels[index] = UInt32(alpha) << 24 | UInt32(red) << 16 | UInt32(code) << 8 | UInt32(blue)
                    index += 1
                } else if code < 256 + 24 {
                    let length = try prefix(code - 256)
                    let distSymbol = try group.dist.read(&reader)
                    let distCode = try prefix(distSymbol)
                    let dist = planeDistance(width, distCode)
                    if reader.atEnd || index < dist || total - index < length {
                        throw WebPLossless.Failure()
                    }
                    for _ in 0..<length {
                        pixels[index] = pixels[index - dist]
                        index += 1
                    }
                } else if cacheSize > 0 && code < 256 + 24 + cacheSize {
                    if reader.atEnd { throw WebPLossless.Failure() }
                    insertCache(&cache, pixels, from: lastCached, to: index, bits: cacheBits(cacheSize))
                    lastCached = index
                    pixels[index] = cache[code - 256 - 24]
                    index += 1
                } else {
                    throw WebPLossless.Failure()
                }
            }
        }
        if reader.eos { throw WebPLossless.Failure() }
        return pixels
    }

    mutating func prefix(_ symbol: Int) throws -> Int {
        if symbol < 4 { return symbol + 1 }
        let extra = (symbol - 2) >> 1
        let offset = (2 + (symbol & 1)) << extra
        let bits = reader.read(extra)
        return offset + bits + 1
    }

    func applyTransforms(_ input: [UInt32], width: Int, height: Int) throws -> [UInt32] {
        var pixels = input
        var currentWidth = width
        for transform in transforms.reversed() {
            switch transform.type {
            case 2:
                for i in 0..<pixels.count {
                    let green = (pixels[i] >> 8) & 0xFF
                    var redBlue = pixels[i] & 0x00FF00FF
                    redBlue = (redBlue &+ ((green << 16) | green)) & 0x00FF00FF
                    pixels[i] = (pixels[i] & 0xFF00FF00) | redBlue
                }
            case 0:
                pixels = inversePredictor(pixels, transform: transform)
                currentWidth = transform.xsize
            case 1:
                pixels = inverseColor(pixels, transform: transform)
                currentWidth = transform.xsize
            case 3:
                pixels = inverseIndex(pixels, transform: transform, width: currentWidth)
                currentWidth = transform.xsize
            default:
                throw WebPLossless.Failure()
            }
        }
        _ = currentWidth
        return pixels
    }
}

private func subsample(_ size: Int, _ bits: Int) -> Int {
    (size + (1 << bits) - 1) >> bits
}

private func cacheBits(_ size: Int) -> Int {
    var bits = 0
    var value = size
    while value > 1 {
        value >>= 1
        bits += 1
    }
    return bits
}

private func insertCache(_ cache: inout [UInt32], _ pixels: [UInt32], from: Int, to: Int, bits: Int) {
    let shift = 32 - bits
    var i = from
    while i < to {
        let pixel = pixels[i]
        let key = Int((pixel &* 0x1E35_A7BD) >> shift)
        cache[key] = pixel
        i += 1
    }
}

private let planeCodes: [UInt8] = [
    0x18, 0x07, 0x17, 0x19, 0x28, 0x06, 0x27, 0x29, 0x16, 0x1A, 0x26, 0x2A,
    0x38, 0x05, 0x37, 0x39, 0x15, 0x1B, 0x36, 0x3A, 0x25, 0x2B, 0x48, 0x04,
    0x47, 0x49, 0x14, 0x1C, 0x35, 0x3B, 0x46, 0x4A, 0x24, 0x2C, 0x58, 0x45,
    0x4B, 0x34, 0x3C, 0x03, 0x57, 0x59, 0x13, 0x1D, 0x56, 0x5A, 0x23, 0x2D,
    0x44, 0x4C, 0x55, 0x5B, 0x33, 0x3D, 0x68, 0x02, 0x67, 0x69, 0x12, 0x1E,
    0x66, 0x6A, 0x22, 0x2E, 0x54, 0x5C, 0x43, 0x4D, 0x65, 0x6B, 0x32, 0x3E,
    0x78, 0x01, 0x77, 0x79, 0x53, 0x5D, 0x11, 0x1F, 0x64, 0x6C, 0x42, 0x4E,
    0x76, 0x7A, 0x21, 0x2F, 0x75, 0x7B, 0x31, 0x3F, 0x63, 0x6D, 0x52, 0x5E,
    0x00, 0x74, 0x7C, 0x41, 0x4F, 0x10, 0x20, 0x62, 0x6E, 0x30, 0x73, 0x7D,
    0x51, 0x5F, 0x40, 0x72, 0x7E, 0x61, 0x6F, 0x50, 0x71, 0x7F, 0x60, 0x70,
]

private func planeDistance(_ width: Int, _ code: Int) -> Int {
    if code > 120 { return code - 120 }
    let packed = Int(planeCodes[code - 1])
    let dist = (packed >> 4) * width + (8 - (packed & 0x0F))
    return dist >= 1 ? dist : 1
}

private func expandPalette(_ palette: [UInt32], colors: Int, bits: Int) -> [UInt32] {
    let finalCount = 1 << (8 >> bits)
    var out = [UInt32](repeating: 0, count: finalCount)
    out[0] = palette[0]
    var bytes = [UInt8](repeating: 0, count: finalCount * 4)
    func store(_ index: Int, _ pixel: UInt32) {
        bytes[index * 4] = UInt8(pixel & 0xFF)
        bytes[index * 4 + 1] = UInt8((pixel >> 8) & 0xFF)
        bytes[index * 4 + 2] = UInt8((pixel >> 16) & 0xFF)
        bytes[index * 4 + 3] = UInt8((pixel >> 24) & 0xFF)
    }
    store(0, palette[0])
    var src = [UInt8](repeating: 0, count: colors * 4)
    for i in 0..<colors {
        let pixel = palette[i]
        src[i * 4] = UInt8(pixel & 0xFF)
        src[i * 4 + 1] = UInt8((pixel >> 8) & 0xFF)
        src[i * 4 + 2] = UInt8((pixel >> 16) & 0xFF)
        src[i * 4 + 3] = UInt8((pixel >> 24) & 0xFF)
    }
    // Palette entries are stored as deltas from the previous entry.
    for i in 4..<(colors * 4) {
        bytes[i] = src[i] &+ bytes[i - 4]
    }
    for i in 0..<finalCount {
        out[i] = UInt32(bytes[i * 4]) | UInt32(bytes[i * 4 + 1]) << 8
            | UInt32(bytes[i * 4 + 2]) << 16 | UInt32(bytes[i * 4 + 3]) << 24
    }
    return out
}

private func inverseIndex(_ input: [UInt32], transform: Transform, width: Int) -> [UInt32] {
    let outWidth = transform.xsize
    let height = transform.ysize
    var out = [UInt32](repeating: 0, count: outWidth * height)
    let bitsPerPixel = 8 >> transform.bits
    if bitsPerPixel >= 8 {
        for i in 0..<out.count {
            let index = Int((input[i] >> 8) & 0xFF)
            out[i] = transform.data[index]
        }
        return out
    }
    let perPixel = 1 << transform.bits
    let mask = (1 << bitsPerPixel) - 1
    for y in 0..<height {
        var x = 0
        var src = y * width
        while x + perPixel <= outWidth {
            var packed = Int((input[src] >> 8) & 0xFF)
            src += 1
            for _ in 0..<perPixel {
                out[y * outWidth + x] = transform.data[packed & mask]
                packed >>= bitsPerPixel
                x += 1
            }
        }
        if x < outWidth {
            var packed = Int((input[src] >> 8) & 0xFF)
            while x < outWidth {
                out[y * outWidth + x] = transform.data[packed & mask]
                packed >>= bitsPerPixel
                x += 1
            }
        }
    }
    return out
}

private func inverseColor(_ input: [UInt32], transform: Transform) -> [UInt32] {
    let width = transform.xsize
    let height = transform.ysize
    let tile = 1 << transform.bits
    let tilesPerRow = subsample(width, transform.bits)
    var out = input
    for y in 0..<height {
        let row = (y >> transform.bits) * tilesPerRow
        var x = 0
        while x < width {
            let code = transform.data[row + (x >> transform.bits)]
            let greenToRed = Int8(truncatingIfNeeded: code & 0xFF)
            let greenToBlue = Int8(truncatingIfNeeded: (code >> 8) & 0xFF)
            let redToBlue = Int8(truncatingIfNeeded: (code >> 16) & 0xFF)
            let end = min(width, x + tile)
            while x < end {
                let pixel = out[y * width + x]
                let green = Int8(truncatingIfNeeded: (pixel >> 8) & 0xFF)
                var red = Int(pixel >> 16) & 0xFF
                var blue = Int(pixel & 0xFF)
                red = (red + colorDelta(greenToRed, green)) & 0xFF
                blue = (blue + colorDelta(greenToBlue, green) + colorDelta(redToBlue, Int8(truncatingIfNeeded: red))) & 0xFF
                out[y * width + x] = (pixel & 0xFF00FF00) | UInt32(red) << 16 | UInt32(blue)
                x += 1
            }
        }
    }
    return out
}

private func colorDelta(_ pred: Int8, _ color: Int8) -> Int {
    (Int(pred) * Int(color)) >> 5
}

private func inversePredictor(_ input: [UInt32], transform: Transform) -> [UInt32] {
    let width = transform.xsize
    let height = transform.ysize
    var out = [UInt32](repeating: 0, count: width * height)
    out[0] = addPixels(input[0], 0xFF00_0000)
    if width > 1 {
        var left = out[0]
        for x in 1..<width {
            left = addPixels(input[x], left)
            out[x] = left
        }
    }
    let tile = 1 << transform.bits
    let tilesPerRow = subsample(width, transform.bits)
    for y in 1..<height {
        out[y * width] = addPixels(input[y * width], out[(y - 1) * width])
        var x = 1
        while x < width {
            let mode = Int((transform.data[(y >> transform.bits) * tilesPerRow + (x >> transform.bits)] >> 8) & 0x0F)
            let end = min(width, (x & ~(tile - 1)) + tile)
            while x < end {
                let left = out[y * width + x - 1]
                let top = out[(y - 1) * width + x]
                let topLeft = out[(y - 1) * width + x - 1]
                let topRight = x + 1 < width ? out[(y - 1) * width + x + 1] : out[(y - 1) * width + width - 1]
                // The last column has no top-right neighbor inside the row. libwebp reads the next
                // stored pixel, which is the first pixel of the current row after it is written... 
                // Predictors 3, 5, 9 and 10 use top[1]. At the right edge that sample is outside
                // the row. libwebp keeps a one-pixel margin and the value there is the top-right
                // of the previous computation only when x+1 < width. At x == width-1 the decoder
                // still indexes top[1], which is the pixel written at the start of the next row
                // only after that row exists. For the last column libwebp uses the pixel at
                // top + 1, and the buffer is allocated with the row stride equal to width, so
                // top[1] is out[y * width], the first pixel of the current row, already written.
                let predicted = predict(mode, left: left, top: top, topLeft: topLeft, topRight: x + 1 < width ? topRight : out[y * width])
                out[y * width + x] = addPixels(input[y * width + x], predicted)
                x += 1
            }
        }
    }
    return out
}

private func predict(_ mode: Int, left: UInt32, top: UInt32, topLeft: UInt32, topRight: UInt32) -> UInt32 {
    switch mode {
    case 0: return 0xFF00_0000
    case 1: return left
    case 2: return top
    case 3: return topRight
    case 4: return topLeft
    case 5: return average3(left, top, topRight)
    case 6: return average2(left, topLeft)
    case 7: return average2(left, top)
    case 8: return average2(topLeft, top)
    case 9: return average2(top, topRight)
    case 10: return average4(left, topLeft, top, topRight)
    case 11: return select(top, left, topLeft)
    case 12: return clampedFull(left, top, topLeft)
    case 13: return clampedHalf(left, top, topLeft)
    default: return 0xFF00_0000
    }
}

private func addPixels(_ a: UInt32, _ b: UInt32) -> UInt32 {
    let alpha = ((a >> 24) &+ (b >> 24)) & 0xFF
    let red = ((a >> 16) &+ (b >> 16)) & 0xFF
    let green = ((a >> 8) &+ (b >> 8)) & 0xFF
    let blue = (a &+ b) & 0xFF
    return alpha << 24 | red << 16 | green << 8 | blue
}

private func average2(_ a: UInt32, _ b: UInt32) -> UInt32 {
    (((a ^ b) & 0xFEFE_FEFE) >> 1) &+ (a & b)
}

private func average3(_ a: UInt32, _ b: UInt32, _ c: UInt32) -> UInt32 {
    average2(average2(a, c), b)
}

private func average4(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) -> UInt32 {
    average2(average2(a, b), average2(c, d))
}

private func clip255(_ value: UInt32) -> UInt32 {
    if value < 256 { return value }
    return ~value >> 24
}

private func select(_ a: UInt32, _ b: UInt32, _ c: UInt32) -> UInt32 {
    func sub3(_ p: UInt32, _ q: UInt32, _ r: UInt32) -> Int {
        abs(Int(q) - Int(r)) - abs(Int(p) - Int(r))
    }
    let score = sub3((a >> 24), (b >> 24), (c >> 24))
        + sub3((a >> 16) & 0xFF, (b >> 16) & 0xFF, (c >> 16) & 0xFF)
        + sub3((a >> 8) & 0xFF, (b >> 8) & 0xFF, (c >> 8) & 0xFF)
        + sub3(a & 0xFF, b & 0xFF, c & 0xFF)
    return score <= 0 ? a : b
}

private func clampedFull(_ left: UInt32, _ top: UInt32, _ topLeft: UInt32) -> UInt32 {
    func channel(_ shift: UInt32) -> UInt32 {
        let a = Int((left >> shift) & 0xFF)
        let b = Int((top >> shift) & 0xFF)
        let c = Int((topLeft >> shift) & 0xFF)
        return clip255(UInt32(bitPattern: Int32(a + b - c)))
    }
    return channel(24) << 24 | channel(16) << 16 | channel(8) << 8 | channel(0)
}

private func clampedHalf(_ left: UInt32, _ top: UInt32, _ topLeft: UInt32) -> UInt32 {
    let ave = average2(left, top)
    func channel(_ shift: UInt32) -> UInt32 {
        let a = Int((ave >> shift) & 0xFF)
        let b = Int((topLeft >> shift) & 0xFF)
        return clip255(UInt32(bitPattern: Int32(a + (a - b) / 2)))
    }
    return channel(24) << 24 | channel(16) << 16 | channel(8) << 8 | channel(0)
}
