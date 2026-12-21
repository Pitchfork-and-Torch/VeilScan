import Foundation
import XCTest

@testable import VeilScanCore

/// Pillow 13 hashes recorded in Fixtures/formats/expect.json.
final class FormatsTests: XCTestCase {
    private let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/formats")

    func testSniffAndDeclaredSize() throws {
        let cases: [(String, String, Int, Int)] = [
            ("rgb.bmp", "BMP", 5, 3),
            ("still.gif", "GIF", 6, 4),
            ("orient.png", "PNG", 4, 6),
            ("rgb.tif", "TIFF", 5, 4),
            ("lossless.webp", "WEBP", 8, 6),
            ("lossy.webp", "WEBP", 8, 6),
        ]
        for (name, format, width, height) in cases {
            let data = try bytes(name)
            XCTAssertEqual(ImageCodec.sniffFormat(data), format, name)
            let size = ImageCodec.declaredSize(data)
            XCTAssertEqual(size?.width, width, name)
            XCTAssertEqual(size?.height, height, name)
        }
        XCTAssertNil(ImageCodec.sniffFormat(Array("not an image".utf8)))
    }

    func testFixturesMatchPillow() throws {
        let expect = try JSONValue.parse([UInt8](try Data(contentsOf: fixtures.appendingPathComponent("expect.json"))))
        guard let rows = expect.arrayValue else {
            return XCTFail("expect.json is not an array")
        }
        for row in rows {
            let name = row["file"]?.stringValue ?? ""
            let data = try bytes(name)
            if let message = row["error"]?.stringValue {
                XCTAssertThrowsError(try ImageCodec.decode(data), name) { error in
                    XCTAssertEqual("\(error)", message, name)
                }
                continue
            }
            let image = try ImageCodec.decode(data)
            XCTAssertEqual(image.format, row["format"]?.stringValue, name)
            XCTAssertEqual(image.mode, row["mode"]?.stringValue, name)
            XCTAssertEqual(image.width, row["size"]?[0]?.intValue, name)
            XCTAssertEqual(image.height, row["size"]?[1]?.intValue, name)
            XCTAssertEqual(SHA256.hex(native(image)), row["pixels"]?.stringValue, name)
            XCTAssertEqual(SHA256.hex(image.rgb().pixels), row["rgb"]?.stringValue, name)
            XCTAssertEqual(SHA256.hex(image.rgba().pixels), row["rgba"]?.stringValue, name)

            let frames = try ImageFrames(data)
            XCTAssertEqual(frames.count, row["n_frames"]?.intValue, name)
            let listed = row["frames"]?.arrayValue ?? []
            XCTAssertEqual(listed.count, frames.count, name)
            for (i, want) in listed.enumerated() {
                let frame = try frames.frame(at: i)
                XCTAssertEqual(frame.mode, want["mode"]?.stringValue, "\(name) frame \(i)")
                XCTAssertEqual(frame.width, want["size"]?[0]?.intValue, "\(name) frame \(i)")
                XCTAssertEqual(frame.height, want["size"]?[1]?.intValue, "\(name) frame \(i)")
                XCTAssertEqual(SHA256.hex(native(frame)), want["pixels"]?.stringValue, "\(name) frame \(i)")
            }

            if let orientation = row["orientation"]?.intValue {
                XCTAssertEqual(try EXIF.orientationChecked(in: data), orientation, name)
                if let turned = row["transposed"] {
                    let image2 = image.exifTransposed(orientation)
                    XCTAssertEqual(image2.mode, turned["mode"]?.stringValue, name)
                    XCTAssertEqual(image2.width, turned["size"]?[0]?.intValue, name)
                    XCTAssertEqual(image2.height, turned["size"]?[1]?.intValue, name)
                    XCTAssertEqual(SHA256.hex(native(image2)), turned["pixels"]?.stringValue, name)
                    XCTAssertEqual(SHA256.hex(image2.rgb().pixels), turned["rgb"]?.stringValue, name)
                }
            } else {
                XCTAssertNil(try EXIF.orientationChecked(in: data), name)
            }
        }
    }

    func testCMYKMatchesPillow() throws {
        let image = try ImageCodec.decode(try bytes("cmyk.tif"))
        XCTAssertEqual(image.mode, "CMYK")
        // Pillow 13: nk = 255 - K; out = nk - MULDIV255(ink, nk).
        XCTAssertEqual(
            image.rgb().pixels,
            [
                255, 255, 255,
                0, 255, 255,
                255, 0, 255,
                255, 255, 0,
                0, 0, 0,
                207, 198, 190,
            ])
    }

    func testMaxPixelsRefusesLargeCanvas() throws {
        let data = try bytes("rgb.bmp")
        XCTAssertThrowsError(try ImageCodec.decode(data, maxPixels: 4))
        XCTAssertNoThrow(try ImageCodec.decode(data, maxPixels: 15))
    }

    private func bytes(_ name: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: fixtures.appendingPathComponent(name)))
    }

    private func native(_ image: DecodedImage) -> [UInt8] {
        if let wide = image.samples16 {
            var out = [UInt8]()
            out.reserveCapacity(wide.count * 2)
            for v in wide {
                out.append(UInt8(v & 255))
                out.append(UInt8(v >> 8))
            }
            return out
        }
        return image.pixels
    }
}
