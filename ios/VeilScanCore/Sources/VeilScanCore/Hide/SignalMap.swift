import Foundation

public struct SignalCell: Equatable, Sendable {
    public var column: Int
    public var row: Int
    public var lsb: Double
    public var payload: Double
    public var watermark: Double
}

public struct SignalRegion: Equatable, Identifiable, Sendable {
    public var id: String
    public var kind: String
    public var label: String
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var intensity: Double
}

public struct SignalBand: Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var values: [Double]
}

public struct SignalMap: Equatable, Sendable {
    public var imageWidth: Int
    public var imageHeight: Int
    public var columns: Int
    public var rows: Int
    public var cells: [SignalCell]
    public var regions: [SignalRegion]
    public var bands: [SignalBand]
}

public enum SignalMapBuilder {
    public static func build(data: [UInt8], columns: Int? = nil, rows: Int? = nil) -> SignalMap? {
        guard let image = try? ImageCodec.decode(data) else { return nil }
        return build(raster: image.rgb(), columns: columns, rows: rows)
    }

    public static func build(raster: Raster, columns: Int? = nil, rows: Int? = nil) -> SignalMap {
        let width = raster.width
        let height = raster.height
        guard width > 0, height > 0, raster.channels > 0 else {
            return SignalMap(
                imageWidth: width, imageHeight: height, columns: 0, rows: 0, cells: [], regions: [], bands: [])
        }
        let cols = min(width, max(1, columns ?? min(48, max(1, width / 8))))
        let rowCount = min(height, max(1, rows ?? min(48, max(1, height / 8))))
        let span = HideMessage.coveredPixels(raster)
        var cells: [SignalCell] = []
        cells.reserveCapacity(cols * rowCount)
        var rawMark = [Double](repeating: 0, count: cols * rowCount)
        for row in 0..<rowCount {
            let y0 = row * height / rowCount
            let y1 = (row + 1) * height / rowCount
            for column in 0..<cols {
                let x0 = column * width / cols
                let x1 = (column + 1) * width / cols
                let lsb = lsbScore(raster, x0: x0, y0: y0, x1: x1, y1: y1)
                let payload = payloadScore(x0: x0, y0: y0, x1: x1, y1: y1, span: span, width: width)
                let mark = watermarkScore(raster, x0: x0, y0: y0, x1: x1, y1: y1)
                rawMark[row * cols + column] = mark
                cells.append(SignalCell(column: column, row: row, lsb: lsb, payload: payload, watermark: 0))
            }
        }
        let peak = rawMark.max() ?? 0
        if peak > 0 {
            for i in cells.indices {
                cells[i].watermark = min(1, max(0, rawMark[i] / peak))
            }
        }
        let regions = regions(cells: cells, columns: cols, rows: rowCount, width: width, height: height, span: span)
        let bands = [
            SignalBand(id: "payload", name: "Hidden text", values: columnMeans(cells, cols, \.payload)),
            SignalBand(id: "lsb", name: "LSB anomaly", values: columnMeans(cells, cols, \.lsb)),
            SignalBand(id: "watermark", name: "Watermark", values: columnMeans(cells, cols, \.watermark)),
        ]
        return SignalMap(
            imageWidth: width, imageHeight: height, columns: cols, rows: rowCount, cells: cells, regions: regions,
            bands: bands)
    }

    private static func columnMeans(_ cells: [SignalCell], _ columns: Int, _ value: (SignalCell) -> Double) -> [Double] {
        var sums = [Double](repeating: 0, count: columns)
        var counts = [Int](repeating: 0, count: columns)
        for cell in cells {
            sums[cell.column] += value(cell)
            counts[cell.column] += 1
        }
        return (0..<columns).map { counts[$0] == 0 ? 0 : sums[$0] / Double(counts[$0]) }
    }

    private static func lsbScore(_ raster: Raster, x0: Int, y0: Int, x1: Int, y1: Int) -> Double {
        if x1 <= x0 || y1 <= y0 { return 0 }
        let ch = raster.channels
        let width = raster.width
        var ones = 0
        var total = 0
        var flips = 0
        var pairs = 0
        for y in y0..<y1 {
            var previous: UInt8 = 0
            var hasPrevious = false
            for x in x0..<x1 {
                let bit = raster.pixels[(y * width + x) * ch] & 1
                ones += Int(bit)
                total += 1
                if hasPrevious {
                    if bit != previous { flips += 1 }
                    pairs += 1
                }
                previous = bit
                hasPrevious = true
            }
        }
        if total == 0 { return 0 }
        let balance = 1 - abs(Double(ones) / Double(total) - 0.5) * 2
        let disorder = pairs == 0 ? 0 : Double(flips) / Double(pairs)
        return min(1, max(0, 0.5 * balance + 0.5 * disorder))
    }

    private static func payloadScore(x0: Int, y0: Int, x1: Int, y1: Int, span: Int, width: Int) -> Double {
        if span <= 0 || x1 <= x0 || y1 <= y0 { return 0 }
        var hit = 0
        var total = 0
        for y in y0..<y1 {
            for x in x0..<x1 {
                total += 1
                if y * width + x < span { hit += 1 }
            }
        }
        return total == 0 ? 0 : Double(hit) / Double(total)
    }

    private static func watermarkScore(_ raster: Raster, x0: Int, y0: Int, x1: Int, y1: Int) -> Double {
        if x1 <= x0 || y1 <= y0 { return 0 }
        var energy = 0.0
        var samples = 0
        for y in y0..<y1 {
            for x in x0..<x1 {
                let here = sample(raster, x, y)
                if x > x0 {
                    energy += abs(here - sample(raster, x - 1, y))
                    samples += 1
                }
                if y > y0 {
                    energy += abs(here - sample(raster, x, y - 1))
                    samples += 1
                }
            }
        }
        return samples == 0 ? 0 : energy / Double(samples)
    }

    private static func sample(_ raster: Raster, _ x: Int, _ y: Int) -> Double {
        let ch = raster.channels
        let used = min(ch, 3)
        let start = (y * raster.width + x) * ch
        var sum = 0
        for c in 0..<used { sum += Int(raster.pixels[start + c] & 0xFE) }
        return Double(sum) / Double(used)
    }

    private static func regions(
        cells: [SignalCell], columns: Int, rows: Int, width: Int, height: Int, span: Int
    ) -> [SignalRegion] {
        var out: [SignalRegion] = []
        if span > 0 {
            let boxW = min(width, span)
            let boxH = min(height, max(1, (span + width - 1) / width))
            var intensity = 0.0
            var count = 0
            for cell in cells where cell.payload > 0 {
                intensity += cell.payload
                count += 1
            }
            out.append(
                SignalRegion(
                    id: "payload", kind: "payload", label: "Hidden text", x: 0, y: 0, width: boxW, height: boxH,
                    intensity: count == 0 ? 1 : intensity / Double(count)))
        }
        let lsbCells = cells.filter { $0.lsb >= 0.55 && $0.payload < 0.5 }.sorted { $0.lsb > $1.lsb }
        for cell in lsbCells.prefix(4) {
            let rect = rect(cell, columns: columns, rows: rows, width: width, height: height)
            out.append(
                SignalRegion(
                    id: "lsb-\(cell.column)-\(cell.row)", kind: "lsb", label: "LSB anomaly", x: rect.x, y: rect.y,
                    width: rect.w, height: rect.h, intensity: cell.lsb))
        }
        let marks = cells.map(\.watermark).sorted()
        let peak = marks.last ?? 0
        let quiet = marks.isEmpty ? 0 : marks[marks.count / 4]
        if peak >= 0.55 && peak - quiet >= 0.25, let cell = cells.max(by: { $0.watermark < $1.watermark }) {
            let rect = rect(cell, columns: columns, rows: rows, width: width, height: height)
            out.append(
                SignalRegion(
                    id: "watermark-\(cell.column)-\(cell.row)", kind: "watermark", label: "Watermark energy",
                    x: rect.x, y: rect.y, width: rect.w, height: rect.h, intensity: cell.watermark))
        }
        return out
    }

    private static func rect(_ cell: SignalCell, columns: Int, rows: Int, width: Int, height: Int) -> (
        x: Int, y: Int, w: Int, h: Int
    ) {
        let x0 = cell.column * width / columns
        let x1 = (cell.column + 1) * width / columns
        let y0 = cell.row * height / rows
        let y1 = (cell.row + 1) * height / rows
        return (x0, y0, max(1, x1 - x0), max(1, y1 - y0))
    }
}
