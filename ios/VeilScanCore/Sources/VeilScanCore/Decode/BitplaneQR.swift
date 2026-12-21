// Port of `veilscan.decode.bitplane_qr`: QR recovery from an LSB bit plane.

/// QR symbols drawn into the low bit plane of a region.
public enum BitplaneQR {
    private static let tile = 16

    private static let finder: [UInt8] = [
        1, 1, 1, 1, 1, 1, 1,
        1, 0, 0, 0, 0, 0, 1,
        1, 0, 1, 1, 1, 0, 1,
        1, 0, 1, 1, 1, 0, 1,
        1, 0, 1, 1, 1, 0, 1,
        1, 0, 0, 0, 0, 0, 1,
        1, 1, 1, 1, 1, 1, 1,
    ]

    /// True when some region of a 0/1 plane has neighbours that agree more than independent
    /// pixels would. LSB noise agrees with its neighbour about half the time; a drawn code
    /// with modules of two pixels or more agrees far more often. Flat areas do not count.
    static func hasStructuredRegion(_ plane: [UInt8], width w: Int, height h: Int) -> Bool {
        let th = h / tile
        let tw = w / tile
        if th < 2 || tw < 2 { return true }
        let hh = th * tile
        let ww = tw * tile
        var mask = [Bool](repeating: false, count: th * tw)
        var any = false
        let area = Float(tile * tile)
        plane.withUnsafeBufferPointer { p in
            for ty in 0..<th {
                for tx in 0..<tw {
                    var ones = 0
                    var sameH = 0
                    var sameV = 0
                    for y in ty * tile..<(ty + 1) * tile {
                        // The last row and column repeat the comparison before them.
                        let yv = y == hh - 1 ? y - 1 : y
                        for x in tx * tile..<(tx + 1) * tile {
                            let xh = x == ww - 1 ? x - 1 : x
                            ones += Int(p[y * w + x])
                            if p[y * w + xh] == p[y * w + xh + 1] { sameH += 1 }
                            if p[yv * w + x] == p[(yv + 1) * w + x] { sameV += 1 }
                        }
                    }
                    // Tile means are exact in single precision, as in the reference.
                    let agree = (Float(sameH) / area + Float(sameV) / area) * 0.5
                    let dens = Float(ones) / area
                    let baseline = dens * dens + (1.0 - dens) * (1.0 - dens)
                    if agree - baseline >= 0.14 && dens >= 0.08 && dens <= 0.92 {
                        mask[ty * tw + tx] = true
                        any = true
                    }
                }
            }
        }
        if !any { return false }

        // 3x3 dilation, then 8-connected regions at least three tiles wide and high.
        var grown = [Bool](repeating: false, count: th * tw)
        for y in 0..<th {
            for x in 0..<tw where mask[y * tw + x] {
                for yy in max(0, y - 1)...min(th - 1, y + 1) {
                    for xx in max(0, x - 1)...min(tw - 1, x + 1) { grown[yy * tw + xx] = true }
                }
            }
        }
        var visited = [Bool](repeating: false, count: th * tw)
        var stack: [Int] = []
        for seed in 0..<th * tw where grown[seed] && !visited[seed] {
            visited[seed] = true
            stack.append(seed)
            var x0 = seed % tw
            var x1 = x0
            var y0 = seed / tw
            var y1 = y0
            while let cur = stack.popLast() {
                let cx = cur % tw
                let cy = cur / tw
                x0 = min(x0, cx)
                x1 = max(x1, cx)
                y0 = min(y0, cy)
                y1 = max(y1, cy)
                for yy in max(0, cy - 1)...min(th - 1, cy + 1) {
                    for xx in max(0, cx - 1)...min(tw - 1, cx + 1) {
                        let k = yy * tw + xx
                        if grown[k] && !visited[k] {
                            visited[k] = true
                            stack.append(k)
                        }
                    }
                }
            }
            if x1 - x0 + 1 >= 3 && y1 - y0 + 1 >= 3 { return true }
        }
        return false
    }

    /// True when a 0/1 plane holds at least two exact one-pixel-module finder patterns of
    /// one polarity, close enough to belong to one symbol. A code drawn at one pixel per
    /// module looks like noise to the agreement test; its finder patterns do not occur by chance.
    static func hasFinderPatterns(_ plane: [UInt8], width w: Int, height h: Int) -> Bool {
        if h < 21 || w < 21 { return false }
        return plane.withUnsafeBufferPointer { p -> Bool in
            for dark in [UInt8(1), UInt8(0)] {
                // Top edge of a finder is seven dark pixels in a row.
                var starts: [Int] = []
                let limit = max(4096, (h * w) / 64)
                var tooMany = false
                rows: for y in 0..<h - 6 {
                    var run = 0
                    let row = y * w
                    for x in 0..<w {
                        if p[row + x] == dark {
                            run += 1
                            if run >= 7 {
                                starts.append(row + x - 6)
                                if starts.count > limit {
                                    tooMany = true
                                    break rows
                                }
                            }
                        } else {
                            run = 0
                        }
                    }
                }
                if starts.isEmpty || tooMany { continue }
                var count = 0
                var xMin = Int.max
                var xMax = Int.min
                var yMin = Int.max
                var yMax = Int.min
                for s in starts {
                    var ok = true
                    check: for dy in 0..<7 {
                        for dx in 0..<7 {
                            let want = finder[dy * 7 + dx] == 1 ? dark : 1 - dark
                            if p[s + dy * w + dx] != want {
                                ok = false
                                break check
                            }
                        }
                    }
                    if ok {
                        count += 1
                        let x = s % w
                        let y = s / w
                        xMin = min(xMin, x)
                        xMax = max(xMax, x)
                        yMin = min(yMin, y)
                        yMax = max(yMax, y)
                    }
                }
                if count < 2 { continue }
                let side = max(xMax + 7 - xMin, yMax + 7 - yMin)
                // Version 40 is 177 modules; anything wider is not one symbol.
                if side > 177 + 8 { continue }
                return true
            }
            return false
        }
    }

    /// False for a plane that reads as independent noise with no finder pattern. Such a
    /// plane cannot decode, and the reader is skipped.
    static func mayHoldCode(_ plane: [UInt8], width: Int, height: Int) -> Bool {
        hasStructuredRegion(plane, width: width, height: height)
            || hasFinderPatterns(plane, width: width, height: height)
    }

    /// QR texts in the bit-0 planes of R, G, B, and their union, both polarities, at
    /// integer upscales. Each text is listed once, in the order it was first read.
    public static func decode(_ image: Raster) -> [String] {
        let w = image.width
        let h = image.height
        let ch = image.channels
        guard ch >= 3, w * h > 0, min(w, h) >= 16 else { return [] }
        var found: [String] = []
        let scales = max(h, w) <= 400 ? [1, 2, 4] : [1, 2]
        let n = w * h
        var plane = [UInt8](repeating: 0, count: n)
        for channel in [0, 1, 2, -1] {
            image.pixels.withUnsafeBufferPointer { px in
                if channel >= 0 {
                    for i in 0..<n { plane[i] = px[i * ch + channel] & 1 }
                } else {
                    for i in 0..<n { plane[i] = (px[i * ch] | px[i * ch + 1] | px[i * ch + 2]) & 1 }
                }
            }
            if !mayHoldCode(plane, width: w, height: h) { continue }
            for inverted in [false, true] {
                let on: UInt8 = inverted ? 0 : 255
                let off: UInt8 = inverted ? 255 : 0
                for scale in scales {
                    var gray = [UInt8](repeating: off, count: n * scale * scale)
                    // Nearest-neighbour upscale by a whole factor repeats each pixel.
                    for y in 0..<h {
                        for x in 0..<w where plane[y * w + x] != 0 {
                            for yy in y * scale..<(y + 1) * scale {
                                let row = yy * w * scale
                                for xx in x * scale..<(x + 1) * scale { gray[row + xx] = on }
                            }
                        }
                    }
                    // The reference detector returns one text per call: the first symbol read.
                    let texts = QRCodeReader.decode(gray: gray, width: w * scale, height: h * scale)
                    guard let value = texts.first, !value.isEmpty else { continue }
                    if !found.contains(where: { $0.unicodeScalars.elementsEqual(value.unicodeScalars) }) {
                        found.append(value)
                    }
                }
            }
        }
        return found
    }
}
