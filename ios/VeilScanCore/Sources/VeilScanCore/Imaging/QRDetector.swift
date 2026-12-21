import Foundation

/// A thresholded image, row-major, one byte per pixel: 1 = dark, 0 = light.
struct QRBitmap {
    var width: Int
    var height: Int
    var dark: [UInt8]
}

/// A finder pattern: center and module pitch along each axis, in pixels.
/// Pixel `k` covers the interval `k ..< k + 1`.
struct QRFinder {
    var cx: Double
    var cy: Double
    var mx: Double
    var my: Double
}

/// A symbol located and decoded in a bitmap, with its bounding box in pixels.
struct QRLocatedSymbol {
    var symbol: QRDecodedSymbol
    var x0: Double
    var y0: Double
    var x1: Double
    var y1: Double
}

/// Locates axis-aligned QR symbols in a bitmap and samples their modules.
///
/// The search expects what the engine hands over: symbols drawn on the pixel grid (any of
/// the four right-angle orientations, mirrored or not), with a module pitch from one pixel up
/// that may differ between the two axes, and with little or no quiet zone.
enum QRDetector {
    // MARK: Finder patterns

    /// Inner three runs of a finder cross-section (light, dark, light) against 1:3:1, and the
    /// two outer dark runs against half a module. The outer runs have no upper bound, so a
    /// finder that touches dark pixels beyond a missing quiet zone still passes.
    @inline(__always)
    private static func isFinderSection(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ e: Int) -> Bool {
        let total = b + c + d
        return c >= 3 && 10 * a >= total && 10 * e >= total
            && abs(10 * b - 2 * total) <= total && abs(10 * d - 2 * total) <= total
            && abs(10 * c - 6 * total) <= 2 * total
    }

    private struct FinderHit {
        var cx: Double
        var cy: Double
        var mx: Double
        var my: Double
    }

    /// Vertical cross-section through (x, y), which is dark: the rows that bound the inner
    /// light ring, or nil when the column does not cross a finder there.
    private static func verticalSection(
        _ px: UnsafePointer<UInt8>, _ w: Int, _ h: Int, _ x: Int, _ y: Int, limit: Int
    ) -> (top: Int, bottom: Int)? {
        let column = px + x
        var up = y
        while up > 0 && column[(up - 1) * w] != 0 {
            up -= 1
            if y - up > limit { return nil }
        }
        var down = y
        while down < h - 1 && column[(down + 1) * w] != 0 {
            down += 1
            if down - y > limit { return nil }
        }
        let c = down - up + 1
        if c < 3 { return nil }
        var lightTop = up
        while lightTop > 0 && column[(lightTop - 1) * w] == 0 {
            lightTop -= 1
            if up - lightTop > limit { return nil }
        }
        let b = up - lightTop
        if b == 0 || lightTop == 0 { return nil }
        var lightBottom = down
        while lightBottom < h - 1 && column[(lightBottom + 1) * w] == 0 {
            lightBottom += 1
            if lightBottom - down > limit { return nil }
        }
        let d = lightBottom - down
        if d == 0 || lightBottom == h - 1 { return nil }
        let reach = max(1, (b + c) / 3)
        var darkTop = lightTop
        while darkTop > 0 && column[(darkTop - 1) * w] != 0 && lightTop - darkTop < reach { darkTop -= 1 }
        var darkBottom = lightBottom
        while darkBottom < h - 1 && column[(darkBottom + 1) * w] != 0 && darkBottom - lightBottom < reach {
            darkBottom += 1
        }
        if !isFinderSection(lightTop - darkTop, b, c, d, darkBottom - lightBottom) { return nil }
        return (lightTop, lightBottom + 1)
    }

    /// Checks a row hit (the columns that bound the inner light ring and the center run) down
    /// a column of its center and against the full pattern.
    private static func confirm(
        _ px: UnsafePointer<UInt8>, _ w: Int, _ h: Int, _ lightLeft: Int, _ centerLeft: Int, _ centerRight: Int,
        _ lightRight: Int, _ y: Int, _ hits: inout [FinderHit]
    ) {
        let c = centerRight - centerLeft
        let limit = 8 * (lightRight - lightLeft) + 8
        let middle = (centerLeft + centerRight - 1) / 2
        // A flipped pixel can break a column or lengthen its runs, so several columns of the
        // center run are read and the hits merged. With modules one pixel wide, where noise
        // gives most row hits, the others are read only when the middle one holds.
        let narrow = c < 6
        let third = c / 3
        let sixth = c / 6
        let half = (c - 1) / 2
        let mx = Double(lightRight - lightLeft) / 5
        let cx = Double(lightLeft + lightRight) / 2
        var k = 0
        while k < 7 {
            var offset = 0
            switch k {
            case 1: offset = -third
            case 2: offset = third
            case 3: offset = -sixth
            case 4: offset = sixth
            case 5: offset = -half
            case 6: offset = half
            default: break
            }
            let repeated = (k >= 3 && offset == 0) || (k >= 5 && (half == third || half == sixth))
            k += 1
            if repeated { continue }
            guard let v = verticalSection(px, w, h, middle + offset, y, limit: limit) else {
                if narrow && k == 1 { return }
                continue
            }
            let my = Double(v.bottom - v.top) / 5
            if mx > 8 * my || my > 8 * mx { continue }
            if patternMismatches(px, w, h, Double(lightLeft) - mx, Double(v.top) - my, mx, my, limit: 5) > 5 { continue }
            hits.append(FinderHit(cx: cx, cy: Double(v.top + v.bottom) / 2, mx: mx, my: my))
        }
    }

    /// All finder patterns in the bitmap.
    ///
    /// Every row is scanned for dark-light-dark-light-dark runs in the ratio 1:1:3:1:1. A row hit
    /// is checked down its center column and then against the full 7 x 7 module pattern, so
    /// noise seldom survives; hits on the same pattern are merged by median.
    static func findFinders(_ bitmap: QRBitmap) -> [QRFinder] {
        let w = bitmap.width
        let h = bitmap.height
        var hits = [FinderHit]()
        // Columns where a row changes value, starting light at the left edge.
        var edges = [Int32](repeating: 0, count: w + 10)
        bitmap.dark.withUnsafeBufferPointer { buffer in
            edges.withUnsafeMutableBufferPointer { edgeBuffer in
                guard let px = buffer.baseAddress, let edge = edgeBuffer.baseAddress else { return }
                for y in 0..<h {
                    let row = px + y * w
                    // A row equal to the one above (an upscaled image) gives the same hits again.
                    if y > 0 && memcmp(row, row - w, w) == 0 { continue }

                    var count = 0
                    var previous: UInt8 = 0
                    var x = 0
                    while x < w {
                        if x > 0 && x + 8 <= w {
                            let here = UnsafeRawPointer(row + x).loadUnaligned(as: UInt64.self)
                            let shifted = UnsafeRawPointer(row + x - 1).loadUnaligned(as: UInt64.self)
                            if here != shifted {
                                for k in 0..<8 {
                                    let v = row[x + k]
                                    edge[count] = Int32(x + k)
                                    count += Int(v ^ previous)
                                    previous = v
                                }
                            }
                            x += 8
                        } else {
                            let v = row[x]
                            edge[count] = Int32(x)
                            count += Int(v ^ previous)
                            previous = v
                            x += 1
                        }
                    }
                    if count & 1 == 1 {
                        edge[count] = Int32(w)
                        count += 1
                    }

                    // Dark run k spans edge[2k] ..< edge[2k + 1].
                    var center = 2
                    while center + 3 < count {
                        let t1 = Int(edge[center - 1])
                        let t2 = Int(edge[center])
                        let t3 = Int(edge[center + 1])
                        if t3 - t2 >= 3 {
                            let t4 = Int(edge[center + 2])
                            if isFinderSection(t1 - Int(edge[center - 2]), t2 - t1, t3 - t2, t4 - t3, Int(edge[center + 3]) - t4) {
                                confirm(px, w, h, t1, t2, t3, t4, y, &hits)
                            }
                        }
                        center += 2
                    }
                }
            }
        }
        return mergeHits(hits)
    }

    /// Modules of the 7 x 7 area at (left, top) that differ from the finder pattern, counted up
    /// to one past `limit`. An area that leaves the image counts as past the limit.
    private static func patternMismatches(
        _ px: UnsafePointer<UInt8>, _ w: Int, _ h: Int, _ left: Double, _ top: Double, _ mx: Double, _ my: Double,
        limit: Int, wholeCell: Bool = false
    ) -> Int {
        if left < -0.5 || top < -0.5 || left + 7 * mx > Double(w) + 0.5 || top + 7 * my > Double(h) + 0.5 {
            return limit + 1
        }
        var wrong = 0
        for i in 0..<7 {
            let ys = pixelSpan(top + Double(i) * my, top + Double(i + 1) * my, h, wholeCell: wholeCell)
            for j in 0..<7 {
                let xs = pixelSpan(left + Double(j) * mx, left + Double(j + 1) * mx, w, wholeCell: wholeCell)
                let ring = max(abs(i - 3), abs(j - 3))
                if (vote(px, w, xs, ys) != 0) != (ring != 2) {
                    wrong += 1
                    if wrong > limit { return wrong }
                }
            }
        }
        return wrong
    }

    /// Finder patterns on the row and the column of the given ones, found by matching the
    /// pattern itself. Pixel noise that breaks every run through a finder leaves most of its
    /// modules right, so the partners of a finder that was seen can still be placed.
    private static func partners(_ bitmap: QRBitmap, of sources: [QRFinder], besides existing: [QRFinder]) -> [QRFinder] {
        let w = bitmap.width
        let h = bitmap.height
        var out = [QRFinder]()
        bitmap.dark.withUnsafeBufferPointer { buffer in
            guard let px = buffer.baseAddress else { return }
            for source in sources {
                for alongRow in [true, false] {
                    let pitch = alongRow ? source.mx : source.my
                    let step = pitch < 3 ? 0.5 : 1.0
                    let extent = Double(alongRow ? w : h)
                    let own = alongRow ? source.cx : source.cy
                    // Offsets keep the sub-pixel phase of the source, whose partners sit a whole
                    // number of modules away.
                    var position = own - 3.5 * pitch
                    position -= (position / step).rounded(.down) * step
                    var best = 9
                    var bestFirst = 0.0
                    var bestLast = 0.0
                    var open = false
                    func close() {
                        if !open { return }
                        open = false
                        let center = (bestFirst + bestLast) / 2 + 3.5 * pitch
                        let found =
                            alongRow
                            ? QRFinder(cx: center, cy: source.cy, mx: source.mx, my: source.my)
                            : QRFinder(cx: source.cx, cy: center, mx: source.mx, my: source.my)
                        for other in existing + out {
                            if abs(other.cx - found.cx) < 3.5 * max(other.mx, found.mx)
                                && abs(other.cy - found.cy) < 3.5 * max(other.my, found.my)
                            {
                                return
                            }
                        }
                        out.append(found)
                    }
                    while position + 7 * pitch <= extent + 0.5 {
                        let wrong =
                            alongRow
                            ? patternMismatches(
                                px, w, h, position, source.cy - 3.5 * source.my, source.mx, source.my, limit: 8, wholeCell: true)
                            : patternMismatches(
                                px, w, h, source.cx - 3.5 * source.mx, position, source.mx, source.my, limit: 8, wholeCell: true)
                        if wrong <= 8 {
                            if !open || wrong < best {
                                best = wrong
                                bestFirst = position
                            }
                            if wrong <= best { bestLast = position }
                            open = true
                        } else {
                            close()
                        }
                        position += step
                    }
                    close()
                }
            }
        }
        return out
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let n = sorted.count
        return n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
    }

    private static func mergeHits(_ hits: [FinderHit]) -> [QRFinder] {
        var groups = [[FinderHit]]()
        for hit in hits {
            var placed = false
            for g in 0..<groups.count {
                let head = groups[g][0]
                if abs(hit.cx - head.cx) <= 2 * max(hit.mx, head.mx) && abs(hit.cy - head.cy) <= 2 * max(hit.my, head.my) {
                    groups[g].append(hit)
                    placed = true
                    break
                }
            }
            if !placed { groups.append([hit]) }
        }
        return groups.map { group in
            QRFinder(
                cx: median(group.map { $0.cx }), cy: median(group.map { $0.cy }),
                mx: median(group.map { $0.mx }), my: median(group.map { $0.my }))
        }
    }

    // MARK: Symbols

    private struct Triple {
        var corner: Int
        var across: Int
        var down: Int
        var modules: Double
    }

    /// Every symbol that decodes. `known` holds symbols already read from another thresholding of
    /// the same image; finders inside them are left alone.
    static func detect(_ bitmap: QRBitmap, known: [QRLocatedSymbol] = []) -> [QRLocatedSymbol] {
        var finders = findFinders(bitmap).filter { f in !known.contains { inside(f, $0) } }
        if finders.isEmpty { return [] }
        var used = [Bool](repeating: false, count: finders.count)
        var found = [QRLocatedSymbol]()
        var attempts = 0
        assemble(bitmap, finders, newFrom: 0, &used, &found, &attempts)

        // A finder left over may belong to a symbol whose other finders are too damaged for the
        // run scan; they are looked for on its row and column, and then on theirs.
        var sources = finders.indices.filter { !used[$0] }.map { finders[$0] }
        for _ in 0..<2 {
            if sources.isEmpty || sources.count > 12 { break }
            let extra = partners(bitmap, of: sources, besides: finders)
            if extra.isEmpty { break }
            let firstNew = finders.count
            finders += extra
            used += [Bool](repeating: false, count: extra.count)
            assemble(bitmap, finders, newFrom: firstNew, &used, &found, &attempts)
            sources = (firstNew..<finders.count).filter { !used[$0] }.map { finders[$0] }
        }
        return found
    }

    private static func inside(_ f: QRFinder, _ symbol: QRLocatedSymbol) -> Bool {
        f.cx >= symbol.x0 && f.cx <= symbol.x1 && f.cy >= symbol.y0 && f.cy <= symbol.y1
    }

    /// Reads every group of three unused finders that can be the corners of a symbol and
    /// includes a finder at index `newFrom` or later.
    private static func assemble(
        _ bitmap: QRBitmap, _ finders: [QRFinder], newFrom: Int, _ used: inout [Bool], _ found: inout [QRLocatedSymbol],
        _ attempts: inout Int
    ) {
        // A symbol has a corner finder with one partner on its row and one on its column.
        var triples = [Triple]()
        for (ia, a) in finders.enumerated() where !used[ia] {
            for (ib, b) in finders.enumerated() where ib != ia && !used[ib] {
                if abs(a.cy - b.cy) > 0.6 * (a.my + b.my) || !similar(a, b) { continue }
                let dx = abs(b.cx - a.cx) / ((a.mx + b.mx) / 2)
                if dx < 10.5 { continue }
                for (ic, c) in finders.enumerated() where ic != ia && ic != ib && !used[ic] {
                    if max(ia, ib, ic) < newFrom { continue }
                    if abs(a.cx - c.cx) > 0.6 * (a.mx + c.mx) || !similar(a, c) { continue }
                    let dy = abs(c.cy - a.cy) / ((a.my + c.my) / 2)
                    if dy < 10.5 || abs(dx - dy) > max(2.5, 0.08 * max(dx, dy)) { continue }
                    triples.append(Triple(corner: ia, across: ib, down: ic, modules: (dx + dy) / 2 + 7))
                }
            }
        }
        triples.sort { $0.modules < $1.modules }

        for triple in triples {
            if used[triple.corner] || used[triple.across] || used[triple.down] { continue }
            attempts += 1
            if attempts > 48 { break }
            if let symbol = read(bitmap, finders[triple.corner], finders[triple.across], finders[triple.down]) {
                for (index, finder) in finders.enumerated() where inside(finder, symbol) { used[index] = true }
                used[triple.corner] = true
                used[triple.across] = true
                used[triple.down] = true
                found.append(symbol)
            }
        }
    }

    private static func similar(_ a: QRFinder, _ b: QRFinder) -> Bool {
        abs(a.mx - b.mx) <= 0.25 * max(a.mx, b.mx) + 0.5 && abs(a.my - b.my) <= 0.25 * max(a.my, b.my) + 0.5
    }

    /// The module grid of one symbol in canonical order (corner finder first): column `j` covers
    /// `originX + j * pitchX` to `originX + (j + 1) * pitchX`, and rows likewise. A pitch is
    /// negative when the canonical axis runs against the image axis.
    private struct Frame {
        var originX: Double
        var originY: Double
        var pitchX: Double
        var pitchY: Double
        var size: Int

        /// Grid through the three finder centers, which sit 3.5 modules inside the symbol.
        init(_ a: QRFinder, _ b: QRFinder, _ c: QRFinder, size: Int) {
            let cornerX = (a.cx + c.cx) / 2
            let cornerY = (a.cy + b.cy) / 2
            pitchX = (b.cx - cornerX) / Double(size - 7)
            pitchY = (c.cy - cornerY) / Double(size - 7)
            originX = cornerX - 3.5 * pitchX
            originY = cornerY - 3.5 * pitchY
            self.size = size
        }
    }

    private static func read(_ bitmap: QRBitmap, _ a: QRFinder, _ b: QRFinder, _ c: QRFinder) -> QRLocatedSymbol? {
        let spanX = abs(b.cx - (a.cx + c.cx) / 2)
        let spanY = abs(c.cy - (a.cy + b.cy) / 2)
        let mx = (a.mx + b.mx + c.mx) / 3
        let my = (a.my + b.my + c.my) / 3
        let estimate = (spanX / mx + spanY / my) / 2 + 7

        // The module pitch seen at a finder is coarse for small modules, so the size is chosen
        // among all plausible ones by how well the two timing patterns alternate on its grid.
        var candidates = [(size: Int, score: Double)]()
        let slack = 3 + 0.2 * estimate
        var size = 21
        while size <= 177 {
            if abs(Double(size) - estimate) <= slack && spanX / Double(size - 7) >= 0.9 && spanY / Double(size - 7) >= 0.9 {
                let score = timingScore(bitmap, Frame(a, b, c, size: size))
                candidates.append((size, score - 0.002 * abs(Double(size) - estimate)))
            }
            size += 4
        }
        candidates.sort { $0.score > $1.score }

        for (rank, candidate) in candidates.enumerated() {
            if rank >= 4 || (rank >= 2 && candidate.score < 0.75) { break }
            var frame = Frame(a, b, c, size: candidate.size)
            if let symbol = decodeFrame(bitmap, frame) { return located(symbol, frame) }
            // Versions 2 and up carry alignment patterns; the one by the far corner pins the
            // far side of the grid when the finder centers leave the pitch slightly off.
            if refineByAlignment(bitmap, &frame) {
                if let symbol = decodeFrame(bitmap, frame) { return located(symbol, frame) }
            }
        }
        return nil
    }

    private static func decodeFrame(_ bitmap: QRBitmap, _ frame: Frame) -> QRDecodedSymbol? {
        for wholeCell in [false, true] {
            let modules = sample(bitmap, frame, wholeCell: wholeCell)
            if let symbol = QRSymbolDecoder.decode(modules: modules, size: frame.size) { return symbol }
        }
        return nil
    }

    private static func located(_ symbol: QRDecodedSymbol, _ frame: Frame) -> QRLocatedSymbol {
        let farX = frame.originX + Double(frame.size) * frame.pitchX
        let farY = frame.originY + Double(frame.size) * frame.pitchY
        return QRLocatedSymbol(
            symbol: symbol, x0: min(frame.originX, farX), y0: min(frame.originY, farY),
            x1: max(frame.originX, farX), y1: max(frame.originY, farY))
    }

    /// Moves the far side of the grid onto the alignment pattern nearest the missing corner.
    /// Returns false when that pattern is not found near its expected place.
    private static func refineByAlignment(_ bitmap: QRBitmap, _ frame: inout Frame) -> Bool {
        guard let version = QRSpec.version(size: frame.size), version >= 2 else { return false }
        let centers = QRSpec.alignmentCenters(version: version)
        let module = centers[centers.count - 1]
        let expectX = frame.originX + (Double(module) + 0.5) * frame.pitchX
        let expectY = frame.originY + (Double(module) + 0.5) * frame.pitchY
        guard let found = findAlignment(bitmap, expectX, expectY, abs(frame.pitchX), abs(frame.pitchY)) else {
            if version == 21 {
                let alt = QRSpec.alignmentCenters(version: 21, openCVLayout: true)
                let m = alt[alt.count - 1]
                let ex = frame.originX + (Double(m) + 0.5) * frame.pitchX
                let ey = frame.originY + (Double(m) + 0.5) * frame.pitchY
                guard let found = findAlignment(bitmap, ex, ey, abs(frame.pitchX), abs(frame.pitchY)) else { return false }
                return applyAlignment(&frame, found: found, module: m)
            }
            return false
        }
        return applyAlignment(&frame, found: found, module: module)
    }

    private static func applyAlignment(_ frame: inout Frame, found: (x: Double, y: Double), module: Int) -> Bool {
        let span = Double(module - 3)
        if span < 1 { return false }
        let cornerX = frame.originX + 3.5 * frame.pitchX
        let cornerY = frame.originY + 3.5 * frame.pitchY
        let pitchX = (found.x - cornerX) / span
        let pitchY = (found.y - cornerY) / span
        if abs(pitchX) < 0.9 || abs(pitchY) < 0.9 { return false }
        if abs(pitchX - frame.pitchX) > 0.35 * abs(frame.pitchX) { return false }
        if abs(pitchY - frame.pitchY) > 0.35 * abs(frame.pitchY) { return false }
        frame.pitchX = pitchX
        frame.pitchY = pitchY
        frame.originX = cornerX - 3.5 * pitchX
        frame.originY = cornerY - 3.5 * pitchY
        return true
    }

    /// Center of a 5 x 5 alignment pattern near (x, y), or nil.
    private static func findAlignment(
        _ bitmap: QRBitmap, _ x: Double, _ y: Double, _ mx: Double, _ my: Double
    ) -> (x: Double, y: Double)? {
        let w = bitmap.width
        let h = bitmap.height
        let radiusX = max(2.0, 1.6 * mx)
        let radiusY = max(2.0, 1.6 * my)
        var best = 6
        var bestX = x
        var bestY = y
        bitmap.dark.withUnsafeBufferPointer { buffer in
            guard let px = buffer.baseAddress else { return }
            var cy = y - radiusY
            while cy <= y + radiusY {
                var cx = x - radiusX
                while cx <= x + radiusX {
                    let wrong = alignmentMismatches(px, w, h, cx - 2.5 * mx, cy - 2.5 * my, mx, my)
                    if wrong < best {
                        best = wrong
                        bestX = cx
                        bestY = cy
                    }
                    cx += mx < 3 ? 0.5 : 1
                }
                cy += my < 3 ? 0.5 : 1
            }
        }
        return best <= 4 ? (bestX, bestY) : nil
    }

    private static func alignmentMismatches(
        _ px: UnsafePointer<UInt8>, _ w: Int, _ h: Int, _ left: Double, _ top: Double, _ mx: Double, _ my: Double
    ) -> Int {
        if left < -0.5 || top < -0.5 || left + 5 * mx > Double(w) + 0.5 || top + 5 * my > Double(h) + 0.5 {
            return 25
        }
        var wrong = 0
        for i in 0..<5 {
            let ys = pixelSpan(top + Double(i) * my, top + Double(i + 1) * my, h, wholeCell: true)
            for j in 0..<5 {
                let xs = pixelSpan(left + Double(j) * mx, left + Double(j + 1) * mx, w, wholeCell: true)
                let ring = max(abs(i - 2), abs(j - 2))
                let expectDark = ring != 1
                if (vote(px, w, xs, ys) != 0) != expectDark {
                    wrong += 1
                    if wrong > 4 { return wrong }
                }
            }
        }
        return wrong
    }

    @inline(__always)
    private static func floorInt(_ v: Double) -> Int {
        let i = Int(v)
        return v < Double(i) ? i - 1 : i
    }

    @inline(__always)
    private static func ceilInt(_ v: Double) -> Int {
        let i = Int(v)
        return v > Double(i) ? i + 1 : i
    }

    /// Pixel range of a cell along one axis. By default the pixels whose centers sit well inside
    /// the cell, which tolerates a grid that is slightly off; with `wholeCell` every pixel whose
    /// center is in the cell, which outvotes more flipped pixels. The pixel under the cell
    /// center when the range would be empty.
    @inline(__always)
    private static func pixelSpan(_ p: Double, _ q: Double, _ limit: Int, wholeCell: Bool = false) -> (Int, Int) {
        let lo = min(p, q)
        let hi = max(p, q)
        let inset = wholeCell ? 0 : 0.2 * (hi - lo) + 0.3
        var first = ceilInt(lo + inset - 0.5)
        var last = ceilInt(hi - inset - 0.5) - 1
        if first > last {
            first = floorInt((lo + hi) * 0.5)
            last = first
        }
        return (min(max(first, 0), limit - 1), min(max(last, 0), limit - 1))
    }

    private static func cellSpans(origin: Double, pitch: Double, size: Int, limit: Int, wholeCell: Bool) -> [(Int, Int)] {
        var out = [(Int, Int)]()
        out.reserveCapacity(size)
        for j in 0..<size {
            out.append(pixelSpan(origin + Double(j) * pitch, origin + Double(j + 1) * pitch, limit, wholeCell: wholeCell))
        }
        return out
    }

    /// Share of timing pattern modules (row 6 and column 6 between the finders) that alternate
    /// as they should on the given grid.
    private static func timingScore(_ bitmap: QRBitmap, _ frame: Frame) -> Double {
        let n = frame.size
        let w = bitmap.width
        let h = bitmap.height
        var right = 0
        bitmap.dark.withUnsafeBufferPointer { buffer in
            guard let px = buffer.baseAddress else { return }
            let fixedRow = pixelSpan(frame.originY + 6 * frame.pitchY, frame.originY + 7 * frame.pitchY, h)
            let fixedColumn = pixelSpan(frame.originX + 6 * frame.pitchX, frame.originX + 7 * frame.pitchX, w)
            for k in 8..<n - 8 {
                let expected: UInt8 = k % 2 == 0 ? 1 : 0
                let xs = pixelSpan(frame.originX + Double(k) * frame.pitchX, frame.originX + Double(k + 1) * frame.pitchX, w)
                if vote(px, w, xs, fixedRow) == expected { right += 1 }
                let ys = pixelSpan(frame.originY + Double(k) * frame.pitchY, frame.originY + Double(k + 1) * frame.pitchY, h)
                if vote(px, w, fixedColumn, ys) == expected { right += 1 }
            }
        }
        return Double(right) / Double(2 * (n - 16))
    }

    /// Majority vote of the bitmap over a pixel rectangle; the middle pixel breaks a tie.
    @inline(__always)
    private static func vote(_ px: UnsafePointer<UInt8>, _ w: Int, _ xs: (Int, Int), _ ys: (Int, Int)) -> UInt8 {
        if xs.0 == xs.1 && ys.0 == ys.1 { return px[ys.0 * w + xs.0] }
        var sum = 0
        var y = ys.0
        while y <= ys.1 {
            let row = px + y * w
            var x = xs.0
            while x <= xs.1 {
                sum += Int(row[x])
                x += 1
            }
            y += 1
        }
        let count = (ys.1 - ys.0 + 1) * (xs.1 - xs.0 + 1)
        if 2 * sum == count { return px[((ys.0 + ys.1) / 2) * w + (xs.0 + xs.1) / 2] }
        return 2 * sum > count ? 1 : 0
    }

    /// Modules of a symbol on a uniform grid, in canonical order (corner finder first).
    private static func sample(_ bitmap: QRBitmap, _ frame: Frame, wholeCell: Bool) -> [UInt8] {
        let size = frame.size
        let columns = cellSpans(origin: frame.originX, pitch: frame.pitchX, size: size, limit: bitmap.width, wholeCell: wholeCell)
        let rows = cellSpans(origin: frame.originY, pitch: frame.pitchY, size: size, limit: bitmap.height, wholeCell: wholeCell)
        var modules = [UInt8](repeating: 0, count: size * size)
        bitmap.dark.withUnsafeBufferPointer { buffer in
            guard let px = buffer.baseAddress else { return }
            for i in 0..<size {
                for j in 0..<size {
                    modules[i * size + j] = vote(px, bitmap.width, columns[j], rows[i])
                }
            }
        }
        return modules
    }
}
