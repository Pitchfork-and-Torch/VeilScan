/// A decoded QR symbol.
struct QRDecodedSymbol: Equatable {
    var text: String
    var version: Int
    /// 0 = L, 1 = M, 2 = Q, 3 = H.
    var level: Int
    var mask: Int
    /// True when the module matrix had to be transposed, which is a mirrored symbol.
    var mirrored: Bool
    /// Codewords changed by error correction, over all blocks.
    var correctedCodewords: Int
    /// Data codewords after error correction.
    var data: [UInt8]
}

/// Module matrix to text: format and version information, unmasking, codeword order,
/// block de-interleaving, Reed-Solomon correction, and the segment reader.
enum QRSymbolDecoder {
    /// Decode a square module matrix, row-major, one byte per module, nonzero = dark.
    ///
    /// The matrix must have its finder patterns at top left, top right, and bottom left.
    /// Both the matrix and its transpose are tried, so a mirrored symbol reads as well.
    /// Nil unless every block passes error correction and the bit stream is well formed.
    static func decode(modules: [UInt8], size: Int) -> QRDecodedSymbol? {
        guard let version = QRSpec.version(size: size), modules.count == size * size else { return nil }
        var bits = [UInt8](repeating: 0, count: size * size)
        for i in 0..<bits.count where modules[i] != 0 { bits[i] = 1 }
        if let found = decodeUpright(bits, size: size, version: version, mirrored: false) { return found }
        var transposed = [UInt8](repeating: 0, count: size * size)
        for y in 0..<size {
            for x in 0..<size { transposed[x * size + y] = bits[y * size + x] }
        }
        return decodeUpright(transposed, size: size, version: version, mirrored: true)
    }

    /// Format words read from both copies, best candidates first, without duplicates.
    static func formatCandidates(_ m: [UInt8], size n: Int) -> [(level: Int, mask: Int)] {
        // Copy around the top-left finder: bit i of the word, least significant first.
        var first = 0
        for i in 0..<6 { first |= Int(m[i * n + 8]) << i }
        first |= Int(m[7 * n + 8]) << 6
        first |= Int(m[8 * n + 8]) << 7
        first |= Int(m[8 * n + 7]) << 8
        for i in 9..<15 { first |= Int(m[8 * n + 14 - i]) << i }
        // Copy split between the top-right and bottom-left finders.
        var second = 0
        for i in 0..<8 { second |= Int(m[8 * n + n - 1 - i]) << i }
        for i in 8..<15 { second |= Int(m[(n - 15 + i) * n + 8]) << i }

        var found = [(level: Int, mask: Int, distance: Int)]()
        for raw in [first, second] {
            if let f = QRSpec.decodeFormat(raw) {
                if !found.contains(where: { $0.level == f.level && $0.mask == f.mask }) { found.append(f) }
            }
        }
        found.sort { $0.distance < $1.distance }
        return found.map { ($0.level, $0.mask) }
    }

    /// Version read from the two version information blocks, when either one decodes.
    static func versionFromInfo(_ m: [UInt8], size n: Int) -> Int? {
        var topRight = 0
        var bottomLeft = 0
        for i in 0..<18 {
            let a = n - 11 + i % 3
            let b = i / 3
            topRight |= Int(m[b * n + a]) << i
            bottomLeft |= Int(m[a * n + b]) << i
        }
        let first = QRSpec.decodeVersion(topRight)
        let second = QRSpec.decodeVersion(bottomLeft)
        if let a = first, let b = second { return a.distance <= b.distance ? a.version : b.version }
        return first?.version ?? second?.version
    }

    private static func decodeUpright(_ m: [UInt8], size n: Int, version: Int, mirrored: Bool) -> QRDecodedSymbol? {
        let formats = formatCandidates(m, size: n)
        if formats.isEmpty { return nil }
        if version >= 7, let stated = versionFromInfo(m, size: n), stated != version { return nil }
        // Symbols from the OpenCV encoder carry a shifted alignment pattern row in version 21.
        let layouts = version == 21 ? [false, true] : [false]
        for openCVLayout in layouts {
            let function = QRSpec.functionModules(version: version, openCVLayout: openCVLayout)
            for format in formats {
                let raw = codewords(m, size: n, version: version, mask: format.mask, function: function)
                guard let (data, corrected) = correctBlocks(raw, version: version, level: format.level) else { continue }
                guard let text = QRPayload.text(data: data, version: version) else { continue }
                return QRDecodedSymbol(
                    text: text, version: version, level: format.level, mask: format.mask,
                    mirrored: mirrored, correctedCodewords: corrected, data: data)
            }
        }
        return nil
    }

    /// Codewords in placement order: column pairs from the right edge, alternating upward and
    /// downward, skipping the vertical timing column.
    static func codewords(_ m: [UInt8], size n: Int, version: Int, mask: Int, function: [UInt8]) -> [UInt8] {
        let total = QRSpec.totalCodewords(version: version)
        var out = [UInt8](repeating: 0, count: total)
        var bitIndex = 0
        let bitLimit = total * 8
        var right = n - 1
        var upward = true
        while right >= 1 {
            if right == 6 { right = 5 }
            for step in 0..<n {
                let y = upward ? n - 1 - step : step
                for j in 0..<2 {
                    let x = right - j
                    let at = y * n + x
                    if function[at] != 0 || bitIndex >= bitLimit { continue }
                    var bit = m[at]
                    if QRSpec.maskBit(mask, x, y) { bit ^= 1 }
                    if bit != 0 { out[bitIndex >> 3] |= UInt8(0x80 >> (bitIndex & 7)) }
                    bitIndex += 1
                }
            }
            upward.toggle()
            right -= 2
        }
        return out
    }

    /// Split the interleaved codewords into blocks, correct each one, and join the data parts.
    static func correctBlocks(_ raw: [UInt8], version: Int, level: Int) -> (data: [UInt8], corrected: Int)? {
        let blocks = Int(QRSpec.blockCount[level][version - 1])
        let ecc = Int(QRSpec.eccPerBlock[level][version - 1])
        let total = raw.count
        let shortData = total / blocks - ecc
        let shortBlocks = blocks - total % blocks
        let dataTotal = total - blocks * ecc
        var data = [UInt8]()
        data.reserveCapacity(dataTotal)
        var corrected = 0
        for b in 0..<blocks {
            let length = shortData + (b < shortBlocks ? 0 : 1)
            var block = [UInt8](repeating: 0, count: length + ecc)
            for i in 0..<shortData { block[i] = raw[i * blocks + b] }
            if length > shortData { block[shortData] = raw[shortData * blocks + b - shortBlocks] }
            for i in 0..<ecc { block[length + i] = raw[dataTotal + i * blocks + b] }
            guard let fixed = QRReedSolomon.correct(&block, eccCount: ecc) else { return nil }
            corrected += fixed
            data.append(contentsOf: block[0..<length])
        }
        return (data, corrected)
    }
}
