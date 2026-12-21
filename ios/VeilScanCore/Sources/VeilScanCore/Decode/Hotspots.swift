// Port of `veilscan.decode.hotspots`: blind LSB hotspot hunt, tiles with decorrelated bit-0 planes.

/// A rectangle whose low bit plane looks unlike the rest of the image.
public struct Hotspot: Equatable, Sendable {
    public var x: Int
    public var y: Int
    public var w: Int
    public var h: Int
    public var score: Double
    public var corr: Double

    public init(x: Int, y: Int, w: Int, h: Int, score: Double, corr: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.score = score
        self.corr = corr
    }

    /// The rectangle grown by `margin` on every side and clipped to the image.
    public func pad(imageWidth: Int, imageHeight: Int, margin: Int = 16) -> Hotspot {
        let x0 = max(0, x - margin)
        let y0 = max(0, y - margin)
        let x1 = min(imageWidth, x + w + margin)
        let y1 = min(imageHeight, y + h + margin)
        return Hotspot(x: x0, y: y0, w: x1 - x0, h: y1 - y0, score: score, corr: corr)
    }

    /// The pixels under the rectangle, clipped to the image the way array slicing clips.
    public func crop(_ image: Raster) -> Raster {
        let x0 = min(max(0, x), image.width)
        let y0 = min(max(0, y), image.height)
        let x1 = min(max(x0, x + w), image.width)
        let y1 = min(max(y0, y + h), image.height)
        return image.cropped(x0: x0, y0: y0, x1: x1, y1: y1)
    }

    public func toJSON() -> JSONValue {
        .object([
            "x": .int(x),
            "y": .int(y),
            "w": .int(w),
            "h": .int(h),
            "score": .double(PyFormat.round(score, 6)),
            "corr": .double(PyFormat.round(corr, 6)),
        ])
    }
}

public enum Hotspots {
    /// Window sizes tried inside a hotspot, as (width, height).
    public static let patchSizes: [(Int, Int)] = [
        (70, 42), (64, 48), (48, 32), (80, 40), (32, 32), (96, 64), (64, 64),
    ]

    /// Group nearby tiles so a report can draw one hull per cluster.
    public static func cluster(_ spots: [Hotspot], dist: Double = 110.0) -> [[Hotspot]] {
        var groups: [[Hotspot]] = []
        for h in spots {
            let cx = Double(h.x) + Double(h.w) / 2.0
            let cy = Double(h.y) + Double(h.h) / 2.0
            var placed = false
            for g in groups.indices {
                var sx = 0.0
                var sy = 0.0
                for i in groups[g] {
                    sx += Double(i.x) + Double(i.w) / 2.0
                    sy += Double(i.y) + Double(i.h) / 2.0
                }
                let gx = sx / Double(groups[g].count)
                let gy = sy / Double(groups[g].count)
                if (cx - gx) * (cx - gx) + (cy - gy) * (cy - gy) <= dist * dist {
                    groups[g].append(h)
                    placed = true
                    break
                }
            }
            if !placed { groups.append([h]) }
        }
        return groups
    }

    /// Pearson correlation of horizontally adjacent values from the pair counts.
    ///
    /// The plane holds only 0 and 1, so the sums are exact integers. `n` pairs, `sx` ones on
    /// the left, `sy` ones on the right, `sxy` pairs with both set. The last steps follow
    /// `numpy.corrcoef`: covariance over n - 1, divide by each deviation, clip to [-1, 1].
    static func correlation(n: Int, sx: Int, sy: Int, sxy: Int) -> Double {
        // A constant side has zero deviation; the reference returns 1.0 for it.
        if n < 64 || sx == 0 || sx == n || sy == 0 || sy == n { return 1.0 }
        let dn = Double(n)
        let fact = 1.0 / Double(n - 1)
        let cxx = Double(sx * (n - sx)) / dn * fact
        let cyy = Double(sy * (n - sy)) / dn * fact
        let cxy = Double(n * sxy - sx * sy) / dn * fact
        let r = cxy / cxx.squareRoot() / cyy.squareRoot()
        return min(1.0, max(-1.0, r))
    }

    /// Correlation between each value of a 0/1 plane and its right neighbour. 1.0 for a
    /// plane that is too small or constant.
    public static func lsbAutocorr(plane: [UInt8], width: Int, height: Int) -> Double {
        if min(width, height) < 8 { return 1.0 }
        var sx = 0
        var sy = 0
        var sxy = 0
        plane.withUnsafeBufferPointer { p in
            for y in 0..<height {
                let row = y * width
                for x in 0..<width - 1 {
                    let a = Int(p[row + x] & 1)
                    let b = Int(p[row + x + 1] & 1)
                    sx += a
                    sy += b
                    sxy += a & b
                }
            }
        }
        return correlation(n: height * (width - 1), sx: sx, sy: sy, sxy: sxy)
    }

    private static func iou(_ a: Hotspot, _ b: Hotspot) -> Double {
        let x0 = max(a.x, b.x)
        let y0 = max(a.y, b.y)
        let x1 = min(a.x + a.w, b.x + b.w)
        let y1 = min(a.y + a.h, b.y + b.h)
        if x1 <= x0 || y1 <= y0 { return 0.0 }
        let inter = (x1 - x0) * (y1 - y0)
        let union = a.w * a.h + b.w * b.h - inter
        return union != 0 ? Double(inter) / Double(union) : 0.0
    }

    private static func nms(_ cands: [Hotspot], iouMax: Double = 0.45, keep: Int = 8) -> [Hotspot] {
        // Highest score first; equal scores keep their input order.
        let order = cands.indices.sorted { a, b in
            cands[a].score != cands[b].score ? cands[a].score > cands[b].score : a < b
        }
        var kept: [Hotspot] = []
        for i in order {
            let h = cands[i]
            if kept.contains(where: { iou(h, $0) > iouMax }) { continue }
            kept.append(h)
            if kept.count >= keep { break }
        }
        return kept
    }

    private static func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        let n = s.count
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2.0
    }

    /// Rectangles inside a hotspot, in the order the decoder tries them. Patch LSB is
    /// sequential only inside its own box. `body` returns false to stop.
    public static func forEachPatchWindow(
        imageWidth: Int, imageHeight: Int, hotspot hs: Hotspot, margin: Int = 24, _ body: (Hotspot) -> Bool
    ) {
        let pad = hs.pad(imageWidth: imageWidth, imageHeight: imageHeight, margin: margin)
        if !body(hs) { return }
        if !body(pad) { return }
        for (pw, ph) in patchSizes {
            if pad.w < pw || pad.h < ph { continue }
            let ymax = pad.y + pad.h - ph
            let xmax = pad.x + pad.w - pw
            var y = pad.y
            while y <= ymax {
                var x = pad.x
                while x <= xmax {
                    if !body(Hotspot(x: x, y: y, w: pw, h: ph, score: hs.score, corr: hs.corr)) { return }
                    x += 2
                }
                y += 2
            }
        }
    }

    /// Lowest LSB autocorrelation tiles, NMS-merged. No coordinates required.
    public static func find(_ image: Raster, tile: Int = 64, step: Int = 16, keep: Int = 12) -> [Hotspot] {
        let w = image.width
        let h = image.height
        let ch = image.channels
        guard ch >= 3, tile > 0, step > 0 else { return [] }
        if min(h, w) < tile {
            var plane = [UInt8](repeating: 0, count: w * h)
            image.pixels.withUnsafeBufferPointer { px in
                for i in 0..<w * h { plane[i] = px[i * ch] & 1 }
            }
            let corr = lsbAutocorr(plane: plane, width: w, height: h)
            return [Hotspot(x: 0, y: 0, w: w, h: h, score: max(0.0, 1.0 - corr), corr: corr)]
        }

        let tilesX = (w - tile) / step + 1
        let tilesY = (h - tile) / step + 1
        let pairs = tile * (tile - 1)
        let degenerate = tile < 8 || pairs < 64
        // Per channel correlation of every tile, from column sums that slide down the image.
        var scores = [Double](repeating: 1.0, count: tilesX * tilesY * 3)
        if !degenerate {
            var colOnes = [Int32](repeating: 0, count: w)
            var colBoth = [Int32](repeating: 0, count: w)
            var prefixOnes = [Int32](repeating: 0, count: w + 1)
            var prefixBoth = [Int32](repeating: 0, count: w + 1)
            image.pixels.withUnsafeBufferPointer { px in
                for c in 0..<3 {
                    for x in 0..<w {
                        colOnes[x] = 0
                        colBoth[x] = 0
                    }
                    func addRow(_ y: Int, _ sign: Int32) {
                        var p = y * w * ch + c
                        var prev = Int32(px[p] & 1)
                        colOnes[0] += sign * prev
                        for x in 1..<w {
                            p += ch
                            let cur = Int32(px[p] & 1)
                            colOnes[x] += sign * cur
                            colBoth[x - 1] += sign * (prev & cur)
                            prev = cur
                        }
                    }
                    var top = 0
                    var bottom = 0
                    for ty in 0..<tilesY {
                        let y = ty * step
                        if y >= bottom {
                            // No overlap with the previous tile row (step at or above tile).
                            for x in 0..<w {
                                colOnes[x] = 0
                                colBoth[x] = 0
                            }
                            top = y
                            bottom = y
                        }
                        while top < y {
                            addRow(top, -1)
                            top += 1
                        }
                        while bottom < y + tile {
                            addRow(bottom, 1)
                            bottom += 1
                        }
                        for x in 0..<w {
                            prefixOnes[x + 1] = prefixOnes[x] + colOnes[x]
                            prefixBoth[x + 1] = prefixBoth[x] + colBoth[x]
                        }
                        for tx in 0..<tilesX {
                            let x = tx * step
                            let sx = Int(prefixOnes[x + tile - 1] - prefixOnes[x])
                            let sy = Int(prefixOnes[x + tile] - prefixOnes[x + 1])
                            let sxy = Int(prefixBoth[x + tile - 1] - prefixBoth[x])
                            scores[(ty * tilesX + tx) * 3 + c] = correlation(n: pairs, sx: sx, sy: sy, sxy: sxy)
                        }
                    }
                }
            }
        }

        var raw: [Hotspot] = []
        raw.reserveCapacity(tilesX * tilesY)
        var corrs = [Double]()
        corrs.reserveCapacity(tilesX * tilesY)
        for ty in 0..<tilesY {
            for tx in 0..<tilesX {
                let k = (ty * tilesX + tx) * 3
                let a = scores[k]
                let b = scores[k + 1]
                let c = scores[k + 2]
                let corr = max(min(a, b), min(max(a, b), c))
                corrs.append(corr)
                raw.append(Hotspot(x: tx * step, y: ty * step, w: tile, h: tile, score: max(0.0, 1.0 - corr), corr: corr))
            }
        }
        if raw.isEmpty { return [] }
        let med = median(corrs)
        let thresh = min(med - 0.08, 0.18)
        var filtered = raw.filter { $0.corr <= thresh }
        if filtered.count < 3 {
            let order = raw.indices.sorted { a, b in
                raw[a].corr != raw[b].corr ? raw[a].corr < raw[b].corr : a < b
            }
            filtered = order.prefix(max(8, keep * 2)).map { raw[$0] }
        }
        return nms(filtered, keep: keep)
    }
}
