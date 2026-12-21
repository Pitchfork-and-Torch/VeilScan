import XCTest

@testable import VeilScanCore

final class SignalMapTests: XCTestCase {
    func testPayloadSitsAtTheOriginOfAnEmbeddedImage() throws {
        var pixels = [UInt8](repeating: 40, count: 64 * 48 * 3)
        for i in 0..<(64 * 48) {
            pixels[i * 3] = UInt8(128 + (i % 7))
            pixels[i * 3 + 1] = 90
            pixels[i * 3 + 2] = 70
        }
        let cover = try XCTUnwrap(PNGWriter.encode(width: 64, height: 48, channels: 3, pixels: pixels))
        let hidden = try HideMessage.embed(
            data: cover, name: "cover.png", message: String(repeating: "abc123 xyz ", count: 8), method: .lsb)
        let map = try XCTUnwrap(SignalMapBuilder.build(data: hidden.bytes, columns: 8, rows: 6))
        XCTAssertEqual(map.imageWidth, 64)
        XCTAssertEqual(map.imageHeight, 48)
        XCTAssertEqual(map.columns, 8)
        XCTAssertEqual(map.rows, 6)
        XCTAssertEqual(map.cells.count, 48)
        let payload = try XCTUnwrap(map.regions.first { $0.kind == "payload" })
        XCTAssertEqual(payload.x, 0)
        XCTAssertEqual(payload.y, 0)
        XCTAssertGreaterThan(payload.width, 0)
        XCTAssertGreaterThan(payload.height, 0)
        let top = mean(map.cells.filter { $0.row == 0 }.map(\.payload))
        let bottom = mean(map.cells.filter { $0.row == map.rows - 1 }.map(\.payload))
        XCTAssertGreaterThan(top, 0.5)
        XCTAssertEqual(bottom, 0, accuracy: 0.001)
        XCTAssertEqual(map.bands.map(\.name), ["Hidden text", "LSB anomaly", "Watermark"])
        XCTAssertEqual(map.bands[0].values.count, 8)
        XCTAssertGreaterThan(map.bands[0].values[0], 0)
    }

    func testFlatPixelsHaveNoLSBAnomalyAndNoiseDoes() {
        let flat = Raster(width: 32, height: 32, channels: 3, fill: 128)
        let flatMap = SignalMapBuilder.build(raster: flat, columns: 4, rows: 4)
        XCTAssertEqual(mean(flatMap.cells.map(\.lsb)), 0, accuracy: 0.001)
        XCTAssertTrue(flatMap.regions.filter { $0.kind == "lsb" }.isEmpty)
        XCTAssertTrue(flatMap.regions.filter { $0.kind == "payload" }.isEmpty)

        var noisy = [UInt8](repeating: 128, count: 32 * 32 * 3)
        var state: UInt32 = 0x12345678
        for y in 24..<32 {
            for x in 24..<32 {
                state = state &* 1664525 &+ 1013904223
                if state & 1 == 1 {
                    noisy[(y * 32 + x) * 3] ^= 1
                }
            }
        }
        let raster = Raster(width: 32, height: 32, channels: 3, pixels: noisy)
        let map = SignalMapBuilder.build(raster: raster, columns: 4, rows: 4)
        let quiet = tryUnwrap(map.cells.first { $0.column == 0 && $0.row == 0 })
        let loud = tryUnwrap(map.cells.first { $0.column == 3 && $0.row == 3 })
        XCTAssertGreaterThan(loud.lsb, quiet.lsb + 0.25)
        let region = map.regions.first { $0.kind == "lsb" }
        XCTAssertNotNil(region)
        XCTAssertGreaterThanOrEqual(region?.x ?? 0, 16)
        XCTAssertGreaterThanOrEqual(region?.y ?? 0, 16)
    }

    func testWatermarkEnergyFollowsTheTexturedSide() {
        var pixels = [UInt8](repeating: 0, count: 32 * 32 * 3)
        for y in 0..<32 {
            for x in 0..<32 {
                let value: UInt8 = x < 16 ? 40 : ((x + y) % 2 == 0 ? 0 : 255)
                let at = (y * 32 + x) * 3
                pixels[at] = value
                pixels[at + 1] = value
                pixels[at + 2] = value
            }
        }
        let map = SignalMapBuilder.build(
            raster: Raster(width: 32, height: 32, channels: 3, pixels: pixels), columns: 4, rows: 4)
        let left = mean(map.cells.filter { $0.column == 0 }.map(\.watermark))
        let right = mean(map.cells.filter { $0.column >= 2 }.map(\.watermark))
        XCTAssertGreaterThan(right, left + 0.4)
        let region = map.regions.first { $0.kind == "watermark" }
        XCTAssertNotNil(region)
        XCTAssertGreaterThanOrEqual(region?.x ?? 0, 16)
    }

    private func mean(_ values: [Double]) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    private func tryUnwrap<T>(_ value: T?) -> T {
        guard let value else {
            XCTFail("missing value")
            fatalError("missing value")
        }
        return value
    }
}
