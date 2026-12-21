/// Bit-plane and visible QR.
/// Port of `veilscan.hunt.bitplanes`, without the sheet renderer.
///
/// Default-depth QR policy. One detector call on a large noise plane is costly, so a
/// sweep of every plane at native size cannot fit the hunt budget. The default sweep
/// runs the detector only where a plane shows structure. Deep runs every plane at full size.
public enum HuntBitplanes {
    static let tile = 16
    static let excess = 0.14
    static let mixLo = 0.08
    static let mixHi = 0.92
    static let maxBoxes = 3
    static let small = 400
    static let medium = 800
    static let large = 1024
    static let areaCap = 24_000_000
    static let channelNames = ["R", "G", "B", "A"]

    static let finder: [UInt8] = [
        1, 1, 1, 1, 1, 1, 1,
        1, 0, 0, 0, 0, 0, 1,
        1, 0, 1, 1, 1, 0, 1,
        1, 0, 1, 1, 1, 0, 1,
        1, 0, 1, 1, 1, 0, 1,
        1, 0, 0, 0, 0, 0, 1,
        1, 1, 1, 1, 1, 1, 1,
    ]

    /// Detector state for one file: the area spent and the cap.
    final class Sweep {
        let deep: Bool
        var spent = 0
        var capped = false
        let onCap: (() -> Void)?
        let expired: (() -> Bool)?

        init(deep: Bool, onCap: (() -> Void)?, expired: (() -> Bool)?) {
            self.deep = deep
            self.onCap = onCap
            self.expired = expired
        }

        func room(_ pixels: Int) -> Bool {
            if let expired, expired() {
                capped = true
                return false
            }
            if deep { return true }
            if spent + pixels > areaCap {
                if !capped { onCap?() }
                capped = true
                return false
            }
            return true
        }

        /// First decoded text, or nil. `img` is 0/255 gray.
        func detect(_ img: [UInt8], width: Int, height: Int) -> String? {
            let pixels = width * height
            if !room(pixels) { return nil }
            spent += pixels
            let found = QRCodeReader.decode(gray: img, width: width, height: height)
            return found.first
        }

        /// Both polarities at each integer upscale. `img` is uint8 0/255.
        func scaled(_ img: [UInt8], width: Int, height: Int, scales: [Int]) -> [String] {
            var out: [String] = []
            for inv in [false, true] {
                let base: [UInt8]
                if inv {
                    var flipped = [UInt8](repeating: 0, count: img.count)
                    for i in 0..<img.count { flipped[i] = 255 &- img[i] }
                    base = flipped
                } else {
                    base = img
                }
                for sc in scales {
                    let im: [UInt8]
                    let w: Int
                    let h: Int
                    if sc == 1 {
                        im = base
                        w = width
                        h = height
                    } else {
                        im = nearest(base, width: width, height: height, scale: sc)
                        w = width * sc
                        h = height * sc
                    }
                    if let val = detect(im, width: w, height: h), !out.contains(val) {
                        out.append(val)
                    }
                }
            }
            return out
        }
    }

    /// Integer nearest-neighbour upscale, matching `cv2.resize(..., INTER_NEAREST)` for a whole factor.
    static func nearest(_ src: [UInt8], width: Int, height: Int, scale: Int) -> [UInt8] {
        let dw = width * scale
        let dh = height * scale
        var out = [UInt8](repeating: 0, count: dw * dh)
        src.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { d in
                for y in 0..<dh {
                    let sy = y / scale
                    for x in 0..<dw {
                        d[y * dw + x] = s[sy * width + x / scale]
                    }
                }
            }
        }
        return out
    }

    /// Regions of a 0/1 plane whose neighbours agree more than independent pixels would.
    ///
    /// LSB noise agrees with its neighbour about half the time. A drawn code
    /// with modules of two pixels or more agrees far more often. Flat areas are
    /// skipped because they hold one value only.
    static func structuredBoxes(_ plane: [UInt8], width w: Int, height h: Int) -> [(Int, Int, Int, Int)] {
        let th = h / tile
        let tw = w / tile
        if th < 2 || tw < 2 { return [(0, 0, w, h)] }
        let hh = th * tile
        let ww = tw * tile
        var sameH = [UInt8](repeating: 0, count: hh * ww)
        var sameV = [UInt8](repeating: 0, count: hh * ww)
        plane.withUnsafeBufferPointer { p in
            for y in 0..<hh {
                let row = y * w
                for x in 0..<ww - 1 {
                    sameH[y * ww + x] = p[row + x + 1] == p[row + x] ? 1 : 0
                }
                sameH[y * ww + ww - 1] = sameH[y * ww + ww - 2]
            }
            for y in 0..<hh - 1 {
                for x in 0..<ww {
                    sameV[y * ww + x] = p[(y + 1) * w + x] == p[y * w + x] ? 1 : 0
                }
            }
            for x in 0..<ww {
                sameV[(hh - 1) * ww + x] = sameV[(hh - 2) * ww + x]
            }
        }
        // INTER_AREA at a whole-number factor is the exact tile mean.
        let agreeH = tileMean(sameH, width: ww, tw: tw, th: th)
        let agreeV = tileMean(sameV, width: ww, tw: tw, th: th)
        var core = [UInt8](repeating: 0, count: hh * ww)
        for y in 0..<hh {
            for x in 0..<ww { core[y * ww + x] = plane[y * w + x] }
        }
        let dens = tileMean(core, width: ww, tw: tw, th: th)
        var mask = [UInt8](repeating: 0, count: tw * th)
        var any = false
        for i in 0..<(tw * th) {
            let agree = (Double(agreeH[i]) + Double(agreeV[i])) * 0.5
            let d = Double(dens[i])
            let baseline = d * d + (1.0 - d) * (1.0 - d)
            if agree - baseline >= excess && d >= mixLo && d <= mixHi {
                mask[i] = 1
                any = true
            }
        }
        if !any { return [] }

        func toPixels(_ x: Int, _ y: Int, _ bw: Int, _ bh: Int) -> (Int, Int, Int, Int) {
            let x0 = max(0, (x - 1) * tile)
            let y0 = max(0, (y - 1) * tile)
            let x1 = x + bw >= tw ? w : min(w, (x + bw + 1) * tile)
            let y1 = y + bh >= th ? h : min(h, (y + bh + 1) * tile)
            return (x0, y0, x1, y1)
        }

        let grown = dilate3(mask, width: tw, height: th)
        let parts = components8(grown, width: tw, height: th)
        var kept: [(area: Int, box: (Int, Int, Int, Int))] = []
        for part in parts where part.bw >= 3 && part.bh >= 3 {
            kept.append((part.area, toPixels(part.x, part.y, part.bw, part.bh)))
        }
        if kept.isEmpty { return [] }
        kept.sort { a, b in
            if a.area != b.area { return a.area > b.area }
            if a.box.0 != b.box.0 { return a.box.0 > b.box.0 }
            if a.box.1 != b.box.1 { return a.box.1 > b.box.1 }
            if a.box.2 != b.box.2 { return a.box.2 > b.box.2 }
            return a.box.3 > b.box.3
        }
        var boxes = kept.prefix(maxBoxes).map(\.box)
        if kept.count > 1 {
            // A code with modules wider than a tile marks only its module edges,
            // which can fall into separate regions. Their union covers the code.
            var minX = tw
            var minY = th
            var maxX = -1
            var maxY = -1
            for y in 0..<th {
                for x in 0..<tw where grown[y * tw + x] != 0 {
                    if x < minX { minX = x }
                    if y < minY { minY = y }
                    if x > maxX { maxX = x }
                    if y > maxY { maxY = y }
                }
            }
            let whole = toPixels(minX, minY, maxX - minX + 1, maxY - minY + 1)
            if !boxes.contains(where: { $0 == whole }) {
                boxes.insert(whole, at: 0)
            }
        }
        return boxes
    }

    /// Tile means of a 0/1 plane, as float32 INTER_AREA at factor `tile`.
    static func tileMean(_ src: [UInt8], width: Int, tw: Int, th: Int) -> [Float] {
        var out = [Float](repeating: 0, count: tw * th)
        let area = Float(tile * tile)
        src.withUnsafeBufferPointer { p in
            for ty in 0..<th {
                for tx in 0..<tw {
                    var sum = 0
                    for y in 0..<tile {
                        let row = (ty * tile + y) * width + tx * tile
                        for x in 0..<tile { sum += Int(p[row + x]) }
                    }
                    out[ty * tw + tx] = Float(sum) / area
                }
            }
        }
        return out
    }

    /// `cv2.dilate` with a 3x3 ones kernel, default anchor, BORDER_CONSTANT 0.
    static func dilate3(_ src: [UInt8], width: Int, height: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                var on: UInt8 = 0
                for dy in -1...1 {
                    let yy = y + dy
                    if yy < 0 || yy >= height { continue }
                    for dx in -1...1 {
                        let xx = x + dx
                        if xx < 0 || xx >= width { continue }
                        if src[yy * width + xx] != 0 { on = 1 }
                    }
                }
                out[y * width + x] = on
            }
        }
        return out
    }

    /// 8-connected components. Label 0 is the background. Stats skip the background.
    static func components8(_ src: [UInt8], width: Int, height: Int) -> [(x: Int, y: Int, bw: Int, bh: Int, area: Int)] {
        var labels = [Int](repeating: 0, count: width * height)
        var parent = [0]
        func find(_ a: Int) -> Int {
            var a = a
            while parent[a] != a {
                parent[a] = parent[parent[a]]
                a = parent[a]
            }
            return a
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra != rb { parent[rb] = ra }
        }
        var next = 1
        for y in 0..<height {
            for x in 0..<width {
                if src[y * width + x] == 0 { continue }
                var neighbors: [Int] = []
                for dy in -1...0 {
                    for dx in -1...1 {
                        if dy == 0 && dx >= 0 { continue }
                        let yy = y + dy
                        let xx = x + dx
                        if yy < 0 || xx < 0 || xx >= width { continue }
                        let lab = labels[yy * width + xx]
                        if lab != 0 { neighbors.append(lab) }
                    }
                }
                if neighbors.isEmpty {
                    labels[y * width + x] = next
                    parent.append(next)
                    next += 1
                } else {
                    let lab = neighbors[0]
                    labels[y * width + x] = lab
                    for other in neighbors.dropFirst() { union(lab, other) }
                }
            }
        }
        var remap = [Int](repeating: 0, count: next)
        var count = 0
        var stats: [(x: Int, y: Int, bw: Int, bh: Int, area: Int)] = []
        for y in 0..<height {
            for x in 0..<width {
                let lab = labels[y * width + x]
                if lab == 0 { continue }
                let root = find(lab)
                if remap[root] == 0 {
                    count += 1
                    remap[root] = count
                    stats.append((x, y, 1, 1, 0))
                }
                let id = remap[root] - 1
                var s = stats[id]
                s.area += 1
                if x < s.x {
                    s.bw += s.x - x
                    s.x = x
                } else if x >= s.x + s.bw {
                    s.bw = x - s.x + 1
                }
                if y < s.y {
                    s.bh += s.y - y
                    s.y = y
                } else if y >= s.y + s.bh {
                    s.bh = y - s.y + 1
                }
                stats[id] = s
            }
        }
        return stats
    }

    /// Boxes around exact one-pixel-module finder patterns, either polarity.
    ///
    /// A code drawn at one pixel per module looks like noise to the agreement
    /// test. Its three 7x7 finder patterns do not occur by chance (2^-49 each).
    static func finderBoxes(_ plane: [UInt8], width w: Int, height h: Int) -> [(Int, Int, Int, Int)] {
        if h < 21 || w < 21 { return [] }
        var out: [(Int, Int, Int, Int)] = []
        for dark: UInt8 in [1, 0] {
            var src = plane
            if dark == 0 {
                for i in 0..<src.count { src[i] = 1 &- plane[i] }
            }
            // Top edge of a finder is seven dark pixels in a row. anchor (0, 0)
            // puts the run start at the marked pixel. Outside the image is 0.
            let rw = w - 6
            let rh = h - 6
            if rw <= 0 || rh <= 0 { continue }
            var runs = [UInt8](repeating: 0, count: rw * rh)
            var count = 0
            src.withUnsafeBufferPointer { p in
                for y in 0..<rh {
                    for x in 0..<rw {
                        var ok: UInt8 = 1
                        let row = y * w + x
                        for k in 0..<7 where p[row + k] == 0 { ok = 0 }
                        runs[y * rw + x] = ok
                        if ok != 0 { count += 1 }
                    }
                }
            }
            if count == 0 || count > max(4096, (h * w) / 64) { continue }
            var xs: [Int] = []
            var ys: [Int] = []
            for y in 0..<rh {
                for x in 0..<rw where runs[y * rw + x] != 0 {
                    var ok = true
                    for dy in 0..<7 {
                        for dx in 0..<7 {
                            if src[(y + dy) * w + x + dx] != finder[dy * 7 + dx] {
                                ok = false
                                break
                            }
                        }
                        if !ok { break }
                    }
                    if ok {
                        xs.append(x)
                        ys.append(y)
                    }
                }
            }
            if ys.count < 2 { continue }
            let x0 = xs.min()!
            let x1 = xs.max()! + 7
            let y0 = ys.min()!
            let y1 = ys.max()! + 7
            let side = max(x1 - x0, y1 - y0)
            if side > 177 + 8 { continue }
            // Finders sit on three corners, so the square from the top-left one
            // covers the symbol. Keep a margin for the quiet zone.
            out.append((max(0, x0 - 8), max(0, y0 - 8), min(w, x0 + side + 8), min(h, y0 + side + 8)))
        }
        return out
    }

    static func crop(_ plane: [UInt8], width: Int, x0: Int, y0: Int, x1: Int, y1: Int) -> (pixels: [UInt8], w: Int, h: Int) {
        let cw = x1 - x0
        let ch = y1 - y0
        var out = [UInt8](repeating: 0, count: cw * ch)
        for y in 0..<ch {
            let src = (y0 + y) * width + x0
            for x in 0..<cw { out[y * cw + x] = plane[src + x] &* 255 }
        }
        return (out, cw, ch)
    }

    /// QR texts in one 0/1 plane.
    static func planeCodes(_ plane: [UInt8], width w: Int, height h: Int, sweep: Sweep) -> [String] {
        if min(h, w) < 16 { return [] }
        if sweep.deep {
            let scales = max(h, w) <= small ? [1, 2, 4] : [1, 2]
            var img = [UInt8](repeating: 0, count: plane.count)
            for i in 0..<plane.count { img[i] = plane[i] &* 255 }
            return sweep.scaled(img, width: w, height: h, scales: scales)
        }
        var found: [String] = []
        for (x0, y0, x1, y1) in structuredBoxes(plane, width: w, height: h) {
            let piece = crop(plane, width: w, x0: x0, y0: y0, x1: x1, y1: y1)
            let side = max(piece.w, piece.h)
            let vals: [String]
            if side <= small {
                vals = sweep.scaled(piece.pixels, width: piece.w, height: piece.h, scales: [1, 2, 4])
            } else if side <= medium {
                vals = sweep.scaled(piece.pixels, width: piece.w, height: piece.h, scales: [1, 2])
            } else if side <= large {
                vals = sweep.scaled(piece.pixels, width: piece.w, height: piece.h, scales: [1])
            } else {
                let f = Double(large) / Double(side)
                let nw = max(16, Int(Double(piece.w) * f))
                let nh = max(16, Int(Double(piece.h) * f))
                let raster = Raster(width: piece.w, height: piece.h, channels: 1, pixels: piece.pixels)
                let smallIm = CVCompat.resizeArea(raster, width: nw, height: nh)
                vals = sweep.scaled(smallIm.pixels, width: nw, height: nh, scales: [1])
            }
            for val in vals where !found.contains(val) { found.append(val) }
        }
        if found.isEmpty {
            for (x0, y0, x1, y1) in finderBoxes(plane, width: w, height: h) {
                let piece = crop(plane, width: w, x0: x0, y0: y0, x1: x1, y1: y1)
                for val in sweep.scaled(piece.pixels, width: piece.w, height: piece.h, scales: [4, 2])
                where !found.contains(val) {
                    found.append(val)
                }
            }
        }
        return found
    }

    /// OpenCV `COLOR_RGB2GRAY` fixed-point weights.
    static func rgbToGray(_ rgba: Raster) -> [UInt8] {
        let n = rgba.width * rgba.height
        var gray = [UInt8](repeating: 0, count: n)
        let pixels = rgba.pixels
        pixels.withUnsafeBufferPointer { p in
            gray.withUnsafeMutableBufferPointer { g in
                var i = 0
                while i < n {
                    let r = Int(p[i * 4])
                    let gch = Int(p[i * 4 + 1])
                    let b = Int(p[i * 4 + 2])
                    // OpenCV 5 COLOR_RGB2GRAY uses the 15-bit weights.
                    let y = (r * 9798 + gch * 19235 + b * 3735 + 16384) >> 15
                    g[i] = UInt8(y)
                    i += 1
                }
            }
        }
        return gray
    }

    /// QR printed in the picture itself, as a phone camera would read it.
    static func visibleCodes(_ rgba: Raster, sweep: Sweep) -> [String] {
        let gray = rgbToGray(rgba)
        let h = rgba.height
        let w = rgba.width
        let side = max(h, w)
        var tries: [(pixels: [UInt8], w: Int, h: Int)] = []
        if side > large {
            let f = Double(large) / Double(side)
            let nw = max(16, Int(Double(w) * f))
            let nh = max(16, Int(Double(h) * f))
            let raster = Raster(width: w, height: h, channels: 1, pixels: gray)
            let shrunk = CVCompat.resizeArea(raster, width: nw, height: nh)
            tries.append((shrunk.pixels, nw, nh))
            if sweep.deep { tries.append((gray, w, h)) }
        } else {
            tries.append((gray, w, h))
            if side <= small {
                tries.append((nearest(gray, width: w, height: h, scale: 2), w * 2, h * 2))
            }
        }
        var found: [String] = []
        for im in tries {
            if let val = sweep.detect(im.pixels, width: im.w, height: im.h), !found.contains(val) {
                found.append(val)
            }
        }
        return found
    }

    static func bitPlane(_ raster: Raster, channel: Int, bit: Int) -> [UInt8] {
        let n = raster.width * raster.height
        var plane = [UInt8](repeating: 0, count: n)
        let c = raster.channels
        raster.pixels.withUnsafeBufferPointer { p in
            for i in 0..<n {
                plane[i] = (p[i * c + channel] >> bit) & 1
            }
        }
        return plane
    }

    /// QR codes in the bit planes and in the picture.
    ///
    /// For a paletted image pass `index`. Its low bit planes are swept. The RGBA
    /// expansion of a palette has no independent sample bits, so its planes are
    /// swept only with deep.
    public static func qrFindings(
        rgba: Raster?, pattern: FlagPattern, deep: Bool = false, visible: Bool = true, planes: Bool = true,
        onCap: (() -> Void)? = nil, expired: (() -> Bool)? = nil, index: Raster? = nil
    ) -> [HuntFinding] {
        guard let rgba, rgba.channels >= 1, min(rgba.width, rgba.height) >= 16 else { return [] }
        let sweep = Sweep(deep: deep, onCap: onCap, expired: expired)
        var seen = Set<String>()
        var out: [HuntFinding] = []

        func add(_ qtext: String, method: String, evidence: String) {
            if !seen.insert(qtext).inserted { return }
            let hits = pattern.findFlags(qtext)
            var extra = JSONObject()
            extra["flags"] = JSONValue(hits)
            out.append(
                HuntFinding(
                    family: "qr", method: method, confidence: hits.isEmpty ? 0.9 : 0.97, evidence: evidence,
                    text: qtext, flagHit: !hits.isEmpty, extra: extra))
        }

        // The picture is read first so the plane sweep cannot use up its detector
        // area. It is reported last, as before.
        let shown = visible && rgba.channels >= 3 ? visibleCodes(rgba, sweep: sweep) : []

        var sweepPlanes = planes
        if sweepPlanes, let index, index.channels == 1 {
            for bit in [0, 1] {
                let plane = bitPlane(index, channel: 0, bit: bit)
                for qtext in planeCodes(plane, width: index.width, height: index.height, sweep: sweep) {
                    add(qtext, method: "bitplane-index\(bit)", evidence: "OpenCV QR on palette index bit plane")
                }
            }
            sweepPlanes = deep
        }
        let c = sweepPlanes ? min(rgba.channels, 4) : 0
        for ch in 0..<c {
            for bit in [0, 1] {
                let plane = bitPlane(rgba, channel: ch, bit: bit)
                for qtext in planeCodes(plane, width: rgba.width, height: rgba.height, sweep: sweep) {
                    add(
                        qtext, method: "bitplane-\(channelNames[ch])\(bit)", evidence: "OpenCV QR on bit plane")
                }
            }
        }
        if rgba.channels >= 3 && sweepPlanes {
            var merged = [UInt8](repeating: 0, count: rgba.width * rgba.height)
            rgba.pixels.withUnsafeBufferPointer { p in
                for i in 0..<merged.count {
                    merged[i] = (p[i * 4] | p[i * 4 + 1] | p[i * 4 + 2]) & 1
                }
            }
            for qtext in planeCodes(merged, width: rgba.width, height: rgba.height, sweep: sweep) {
                add(qtext, method: "lsb-rgb", evidence: "OpenCV QR on RGB LSB")
            }
        }
        for qtext in shown {
            add(qtext, method: "visible", evidence: "OpenCV QR on the picture")
        }
        return out
    }
}
