import Foundation
import XCTest

@testable import VeilScanCore

final class DecodeTests: XCTestCase {
    /// Every row of the decode manifest decodes to the recorded answer, and the file is the recorded file.
    func testManifestRows() throws {
        let manifest = try Repo.json("tests/vectors/decode/manifest.json")
        var rows = 0
        for key in ["vectors", "clean"] {
            for row in manifest[key]?.arrayValue ?? [] {
                let name = try XCTUnwrap(row["name"]?.stringValue)
                let data = try Repo.bytes("tests/vectors/decode/" + name)
                XCTAssertEqual(SHA256.hex(data), row["sha256"]?.stringValue, name)
                let result = KeylessDecoder.decode(data)
                XCTAssertEqual(result.found, row["found"]?.boolValue, name)
                XCTAssertEqual(result.text, row["text"]?.stringValue, name)
                XCTAssertEqual(result.family, row["family"]?.stringValue, name)
                XCTAssertEqual(result.layout, row["layout"]?.stringValue, name)
                rows += 1
            }
        }
        XCTAssertEqual(rows, 40)
    }

    func testSpecimenDecodesFromTheRedPlane() throws {
        let result = KeylessDecoder.decode(try Repo.bytes("examples/specimen-hello.png"))
        XCTAssertTrue(result.found)
        XCTAssertEqual(result.family, "lsb")
        XCTAssertEqual(result.text, "The veil is in the pixels.")
        XCTAssertEqual(result.layout, "r-bit0-msb")
        XCTAssertEqual(result.confidence, 1.0)
        XCTAssertEqual(result.notes, ["LSB hotspot at (112,352) 64x64 corr=-0.043 (blind tile hunt, no prior box)."])
        XCTAssertEqual(result.hotspots.first?.x, 112)
        XCTAssertEqual(result.hotspots.first?.y, 352)
    }

    /// Decode applies EXIF orientation before the LSB hunt, as `ImageOps.exif_transpose` does.
    func testDecodeTransposesExifOrientation() throws {
        let data = try Repo.bytes("ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/decode/orient6.jpg")
        let (pixels, kind, notes) = Container.loadRawRGB(data)
        let raster = try XCTUnwrap(pixels)
        XCTAssertEqual(kind, "jpeg")
        XCTAssertEqual(notes, [])
        XCTAssertEqual(raster.width, 16)
        XCTAssertEqual(raster.height, 32)
        let result = KeylessDecoder.decode(data)
        XCTAssertFalse(result.found)
        XCTAssertEqual(result.hotspots.first?.w, 16)
        XCTAssertEqual(result.hotspots.first?.h, 32)
        XCTAssertEqual(
            result.notes.contains("LSB hotspot at (0,0) 16x32 corr=0.462 (blind tile hunt, no prior box)."),
            true)
    }

    /// A JSteg walk of the luma plane recovers a message the spatial LSB path cannot.
    func testJStegWalkRecoversAPlantedMessage() throws {
        let data = try Repo.bytes("ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/decode/jsteg-message.jpg")
        let result = KeylessDecoder.decode(data)
        XCTAssertTrue(result.found)
        XCTAssertEqual(result.family, "jsteg")
        XCTAssertEqual(result.layout, "jsteg-Y-nz-zz-msb")
        XCTAssertEqual(result.text, "meet at the north gate")
    }

    func testHuntOnlyKindsAreRefused() throws {
        let result = KeylessDecoder.decode(try Repo.bytes("tests/vectors/decode/wav-info-note.wav"))
        XCTAssertFalse(result.found)
        XCTAssertEqual(result.kind, "wav")
        XCTAssertEqual(result.notes, ["WAV is a hunt target. Keyless image decode does not read it."])
    }
}
