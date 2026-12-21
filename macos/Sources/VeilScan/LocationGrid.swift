import Foundation

enum MapLayer: String, CaseIterable, Identifiable, Sendable {
    case combined
    case lsb
    case energy
    case text

    var id: String { rawValue }

    var title: String {
        switch self {
        case .combined: return "Combined"
        case .lsb: return "LSB"
        case .energy: return "Energy"
        case .text: return "Text"
        }
    }
}

struct MapCell: Identifiable, Sendable {
    var id: String
    var x: Int
    var y: Int
    var w: Int
    var h: Int
    var lsb: Double
    var energy: Double
    var text: Double
    var lsbShade: Double
    var energyShade: Double
}

struct MapChannel: Identifiable, Sendable {
    var id: String
    var name: String
    var lsb: Double
}

struct MapRegion: Identifiable, Sendable {
    var id: String
    var name: String
    var lsb: Double
    var energy: Double
}

struct LocationMap: Sendable {
    var width: Int
    var height: Int
    var cells: [MapCell]
    var channels: [MapChannel]
    var regions: [MapRegion]
    var summary: String
    var text: String?
}

enum LocationGrid {
    static func analyze(raster: Raster, file: Data) -> LocationMap {
        let width = raster.width
        let height = raster.height
        let rgb = raster.rgb
        let trace = HideFormat.trace(raster: raster, file: file)
        let cell = max(8, max(width, height) / 28)
        var cells: [MapCell] = []
        var rawEnergy: [Double] = []
        var rawLSB: [Double] = []
        var row = 0
        var y = 0
        while y < height {
            let y1 = min(height, y + cell)
            var col = 0
            var x = 0
            while x < width {
                let x1 = min(width, x + cell)
                let measured = measure(rgb: rgb, width: width, x0: x, y0: y, x1: x1, y1: y1, mark: trace.mark)
                cells.append(
                    MapCell(
                        id: "r\(row)c\(col)",
                        x: x,
                        y: y,
                        w: x1 - x,
                        h: y1 - y,
                        lsb: measured.lsb,
                        energy: measured.energy,
                        text: measured.text,
                        lsbShade: 0,
                        energyShade: 0
                    )
                )
                rawLSB.append(measured.lsb)
                rawEnergy.append(measured.energy)
                col += 1
                x = x1
            }
            row += 1
            y = y1
        }
        let lsbLo = percentile(rawLSB, 0.20)
        let lsbHi = percentile(rawLSB, 0.95)
        let lsbSpan = max(0.08, lsbHi - lsbLo)
        let energyHi = max(percentile(rawEnergy, 0.95), 0.001)
        for index in cells.indices {
            let lsb = cells[index].lsb
            let energy = cells[index].energy
            cells[index].lsbShade = clamp((lsb - lsbLo) / lsbSpan)
            cells[index].energyShade = clamp(energy / energyHi)
            cells[index].energy = clamp(energy / energyHi)
        }
        let channels = channelBalances(rgb: rgb, width: width, height: height)
        let regions = quadrants(cells: cells, width: width, height: height)
        return LocationMap(
            width: width,
            height: height,
            cells: cells,
            channels: channels,
            regions: regions,
            summary: trace.summary,
            text: trace.text
        )
    }

    private static func measure(
        rgb: [UInt8],
        width: Int,
        x0: Int,
        y0: Int,
        x1: Int,
        y1: Int,
        mark: SpatialMark?
    ) -> (lsb: Double, energy: Double, text: Double) {
        var hist = [[Int]](repeating: [Int](repeating: 0, count: 256), count: 3)
        var lap: Int64 = 0
        var count = 0
        var covered = 0
        for y in y0..<y1 {
            let row = y * width
            for x in x0..<x1 {
                let index = (row + x) * 3
                hist[0][Int(rgb[index])] += 1
                hist[1][Int(rgb[index + 1])] += 1
                hist[2][Int(rgb[index + 2])] += 1
                let center = Int(rgb[index]) + Int(rgb[index + 1]) + Int(rgb[index + 2])
                let left = x > 0 ? gray(rgb, width, x - 1, y) : center
                let right = x + 1 < width ? gray(rgb, width, x + 1, y) : center
                let up = y > 0 ? gray(rgb, width, x, y - 1) : center
                let down = y + 1 < rgb.count / (width * 3) ? gray(rgb, width, x, y + 1) : center
                lap += Int64(abs(center * 4 - left - right - up - down))
                count += 1
                if mark?.covers(x: x, y: y, width: width) == true {
                    covered += 1
                }
            }
        }
        let lsb = (balance(hist[0]) + balance(hist[1]) + balance(hist[2])) / 3
        let energy = count > 0 ? Double(lap) / Double(count) : 0
        let text = count > 0 ? Double(covered) / Double(count) : 0
        return (lsb, energy, text)
    }

    private static func gray(_ rgb: [UInt8], _ width: Int, _ x: Int, _ y: Int) -> Int {
        let index = (y * width + x) * 3
        return Int(rgb[index]) + Int(rgb[index + 1]) + Int(rgb[index + 2])
    }

    private static func balance(_ hist: [Int]) -> Double {
        var acc = 0.0
        var pairs = 0
        for bin in 0..<128 {
            let even = hist[bin * 2]
            let odd = hist[bin * 2 + 1]
            let sum = even + odd
            if sum < 8 { continue }
            acc += 1.0 - Double(abs(even - odd)) / Double(sum)
            pairs += 1
        }
        if pairs == 0 { return 0 }
        return acc / Double(pairs)
    }

    private static func channelBalances(rgb: [UInt8], width: Int, height: Int) -> [MapChannel] {
        var hist = [[Int]](repeating: [Int](repeating: 0, count: 256), count: 3)
        let pixels = width * height
        if rgb.count < pixels * 3 {
            return [
                MapChannel(id: "r", name: "R", lsb: 0),
                MapChannel(id: "g", name: "G", lsb: 0),
                MapChannel(id: "b", name: "B", lsb: 0),
            ]
        }
        for pixel in 0..<pixels {
            let index = pixel * 3
            hist[0][Int(rgb[index])] += 1
            hist[1][Int(rgb[index + 1])] += 1
            hist[2][Int(rgb[index + 2])] += 1
        }
        return [
            MapChannel(id: "r", name: "R", lsb: balance(hist[0])),
            MapChannel(id: "g", name: "G", lsb: balance(hist[1])),
            MapChannel(id: "b", name: "B", lsb: balance(hist[2])),
        ]
    }

    private struct QuadSum {
        var lsb = 0.0
        var energy = 0.0
        var n = 0
    }

    private static func quadrants(cells: [MapCell], width: Int, height: Int) -> [MapRegion] {
        let names = ["Top left", "Top right", "Bottom left", "Bottom right"]
        var sums = [QuadSum](repeating: QuadSum(), count: 4)
        for cell in cells {
            let cx = cell.x + cell.w / 2
            let cy = cell.y + cell.h / 2
            let col = cx >= width / 2 ? 1 : 0
            let row = cy >= height / 2 ? 1 : 0
            let slot = row * 2 + col
            sums[slot].lsb += cell.lsb
            sums[slot].energy += cell.energy
            sums[slot].n += 1
        }
        return names.enumerated().map { index, name in
            let n = max(sums[index].n, 1)
            return MapRegion(
                id: name,
                name: name,
                lsb: sums[index].lsb / Double(n),
                energy: sums[index].energy / Double(n)
            )
        }
    }

    private static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[index]
    }

    private static func clamp(_ value: Double) -> Double {
        min(1, max(0, value))
    }
}

#if VEILSCAN_HIDE_SELFTEST
enum LocationSelfTest {
    static func run() -> Int32 {
        var failed = 0
        func check(_ name: String, _ ok: Bool) {
            if !ok {
                failed += 1
                FileHandle.standardError.write(Data("FAIL \(name)\n".utf8))
            }
        }
        var pixels = [UInt8](repeating: 40, count: 64 * 64 * 3)
        let cover = Raster(width: 64, height: 64, rgb: pixels)
        let request = HideRequest(
            file: Data(),
            raster: cover,
            exactPNG: true,
            message: "Hello map",
            passphrase: "",
            method: .lsb
        )
        guard let built = try? HideFormat.build(request),
              let hidden = try? PngImage.raster(from: [UInt8](built.bytes)) else {
            check("map-build", false)
            return 1
        }
        let map = LocationGrid.analyze(raster: hidden, file: built.bytes)
        let top = map.cells.filter { $0.y == 0 }
        let bottom = map.cells.filter { $0.y >= 8 }
        check("map-top", top.contains { $0.text > 0.1 })
        check("map-bottom", !bottom.isEmpty && bottom.allSatisfy { $0.text == 0 })
        check("map-text", map.text == "Hello map")
        check("map-channels", map.channels.count == 3 && map.regions.count == 4)
        for y in 0..<32 {
            for x in 0..<32 {
                let index = (y * 64 + x) * 3
                pixels[index] = UInt8((x * 13 + y * 7) & 0xFF)
                pixels[index + 1] = UInt8((x * 3 + y * 11) & 0xFF)
                pixels[index + 2] = UInt8((x * 9 + y * 5) & 0xFF)
            }
        }
        let varied = LocationGrid.analyze(raster: Raster(width: 64, height: 64, rgb: pixels), file: Data())
        let busy = varied.regions.first { $0.name == "Top left" }?.energy ?? 0
        let quiet = varied.regions.first { $0.name == "Bottom right" }?.energy ?? 1
        check("map-energy", busy > quiet)
        if failed == 0 {
            FileHandle.standardOutput.write(Data("map ok\n".utf8))
        }
        return failed == 0 ? 0 : 1
    }
}
#endif
