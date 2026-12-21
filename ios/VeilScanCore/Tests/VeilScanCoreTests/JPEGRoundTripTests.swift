import XCTest

@testable import VeilScanCore

/// `JPEGCodec.roundtrip` against `veilscan.image_io.jpeg_roundtrip` (OpenCV 5.1) on
/// rasters both sides generate from the same formulas.
final class JPEGRoundTripTests: XCTestCase {
    static func gradient(_ width: Int, _ height: Int) -> Raster {
        var pixels = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 3
                pixels[i] = UInt8((x * 7 + y * 3) & 255)
                pixels[i + 1] = UInt8((x * y + 40) & 255)
                pixels[i + 2] = UInt8((255 - x * 5 - y * 11) & 255)
            }
        }
        return Raster(width: width, height: height, channels: 3, pixels: pixels)
    }

    static func noise(_ width: Int, _ height: Int) -> Raster {
        var pixels = [UInt8](repeating: 0, count: width * height * 3)
        var state = width * 1000 + height
        for i in 0..<pixels.count {
            state = (state * 1_103_515_245 + 12345) & 0x7FFF_FFFF
            pixels[i] = UInt8((state >> 16) & 255)
        }
        return Raster(width: width, height: height, channels: 3, pixels: pixels)
    }

    func testMatchesReference() throws {
        let manifest = try Repo.json(JPEGDecodeTests.fixtures + "expected.json")
        let cases = manifest["roundtrip"]?.arrayValue ?? []
        XCTAssertEqual(cases.count, 126)
        for entry in cases {
            let width = entry["width"]?.intValue ?? 0
            let height = entry["height"]?.intValue ?? 0
            let quality = entry["quality"]?.intValue ?? 0
            let kind = entry["kind"]?.stringValue ?? ""
            let raster = kind == "gradient" ? Self.gradient(width, height) : Self.noise(width, height)
            let result = JPEGCodec.roundtrip(raster, quality: quality)
            XCTAssertEqual(result.width, width)
            XCTAssertEqual(result.height, height)
            XCTAssertEqual(result.channels, 3)
            XCTAssertEqual(
                SHA256.hex(result.pixels), entry["sha256"]?.stringValue, "\(kind) \(width)x\(height) quality \(quality)")
        }
    }

    func testQualityRangeAndShape() {
        let raster = Self.noise(20, 12)
        // OpenCV clamps the quality to 0...100, and quality 0 scales like quality 1.
        XCTAssertEqual(JPEGCodec.roundtrip(raster, quality: -7), JPEGCodec.roundtrip(raster, quality: 0))
        XCTAssertEqual(JPEGCodec.roundtrip(raster, quality: 0), JPEGCodec.roundtrip(raster, quality: 1))
        XCTAssertEqual(JPEGCodec.roundtrip(raster, quality: 400), JPEGCodec.roundtrip(raster, quality: 100))
        XCTAssertNotEqual(JPEGCodec.roundtrip(raster, quality: 50), JPEGCodec.roundtrip(raster, quality: 51))

        // Higher quality stays closer to the source.
        func distance(_ quality: Int) -> Int {
            let out = JPEGCodec.roundtrip(raster, quality: quality)
            return zip(out.pixels, raster.pixels).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        }
        XCTAssertLessThan(distance(95), distance(40))
        XCTAssertLessThan(distance(40), distance(5))

        // A flat picture survives unchanged.
        let flat = Raster(width: 9, height: 5, channels: 3, pixels: [UInt8](repeating: 200, count: 135))
        XCTAssertEqual(JPEGCodec.roundtrip(flat, quality: 75), flat)
    }
}
