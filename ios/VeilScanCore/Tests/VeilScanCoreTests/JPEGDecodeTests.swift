import XCTest

@testable import VeilScanCore

/// JPEG reader against values recorded from Pillow 13 (pixels, scaled gray) and
/// jpeglib (coefficients). `Fixtures/jpeg/expected.json` lists one case per file or
/// per edited copy of a file.
final class JPEGDecodeTests: XCTestCase {
    static let fixtures = "ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/jpeg/"

    static func int16Bytes(_ values: [Int16]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(values.count * 2)
        for value in values {
            let u = UInt16(bitPattern: value)
            out.append(UInt8(u & 0xFF))
            out.append(UInt8(u >> 8))
        }
        return out
    }

    static func uint16Bytes(_ values: [UInt16]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(values.count * 2)
        for value in values {
            out.append(UInt8(value & 0xFF))
            out.append(UInt8(value >> 8))
        }
        return out
    }

    /// Offsets of the frame header and of the first byte after the first scan header.
    static func frame(_ data: [UInt8]) -> (sof: Int, scan: Int) {
        var i = 2
        var sof = 0
        while i + 4 <= data.count {
            let marker = data[i + 1]
            let length = Int(data[i + 2]) << 8 | Int(data[i + 3])
            if marker == 0xC0 || marker == 0xC1 || marker == 0xC2 { sof = i }
            i += length + 2
            if marker == 0xDA { break }
        }
        return (sof, i)
    }

    /// The edits the fixture generator applies, in the same order.
    static func edited(_ source: [UInt8], _ edit: JSONValue?) -> [UInt8] {
        guard let edit else { return source }
        var data = source
        let sof = frame(data).sof
        if let height = edit["height"]?.intValue {
            data[sof + 5] = UInt8(height >> 8)
            data[sof + 6] = UInt8(height & 0xFF)
        }
        if let marker = edit["sof"]?.intValue { data[sof + 1] = UInt8(marker) }
        if let precision = edit["precision"]?.intValue { data[sof + 4] = UInt8(precision) }
        if let flip = edit["flip"]?.intValue { data[flip] ^= 0x10 }
        if let cut = edit["cut"]?.intValue { data = Array(data[..<cut]) }
        if let prefix = edit["prefix"]?.arrayValue { data = prefix.map { UInt8($0.intValue ?? 0) } + data }
        if edit["eoi"] != nil { data += [0xFF, 0xD9] }
        return data
    }

    func checkDecode(_ data: [UInt8], _ expected: JSONValue, _ name: String) {
        do {
            let image = try JPEGCodec.decodeImage(data)
            XCTAssertNil(expected["error"], "\(name): decoded, reference raises")
            XCTAssertEqual(image.format, "JPEG", name)
            XCTAssertEqual(image.mode, expected["mode"]?.stringValue, name)
            XCTAssertEqual(image.width, expected["width"]?.intValue, name)
            XCTAssertEqual(image.height, expected["height"]?.intValue, name)
            XCTAssertEqual(image.pixels.count, image.width * image.height * image.channels, name)
            XCTAssertEqual(SHA256.hex(image.pixels), expected["sha256"]?.stringValue, "\(name): pixels")
        } catch let error as ImageDecodeError {
            XCTAssertEqual(error.message, expected["error"]?.stringValue, name)
        } catch {
            XCTFail("\(name): \(error)")
        }
    }

    func checkCoefficients(_ data: [UInt8], _ expected: JSONValue, _ name: String) {
        guard let coefficients = try? JPEGCodec.readDCT(data) else {
            XCTAssertNotNil(expected["error"], "\(name): coefficient read failed")
            return
        }
        XCTAssertNil(expected["error"], "\(name): coefficients read, reference raises")
        XCTAssertEqual(coefficients.width, expected["width"]?.intValue, name)
        XCTAssertEqual(coefficients.height, expected["height"]?.intValue, name)
        let components = expected["components"]?.arrayValue ?? []
        XCTAssertEqual(coefficients.components.count, components.count, name)
        for (component, want) in zip(coefficients.components, components) {
            XCTAssertEqual(component.blocksHigh, want["blocks_high"]?.intValue, name)
            XCTAssertEqual(component.blocksWide, want["blocks_wide"]?.intValue, name)
            XCTAssertEqual(component.blocks.count, component.blocksHigh * component.blocksWide * 64, name)
            XCTAssertEqual(
                SHA256.hex(Self.int16Bytes(component.blocks)), want["sha256"]?.stringValue, "\(name): coefficients")
            XCTAssertEqual(
                SHA256.hex(Self.uint16Bytes(component.quantTable)), want["quant_sha256"]?.stringValue,
                "\(name): quantization table")
        }
    }

    func checkGray(_ data: [UInt8], _ expected: JSONValue, _ name: String) {
        for denominator in [1, 2, 4, 8] {
            guard let want = expected[String(denominator)] else { continue }
            let label = "\(name) at 1/\(denominator)"
            do {
                let raster = try JPEGCodec.decodeScaledGray(data, denominator: denominator)
                XCTAssertNil(want["error"], "\(label): decoded, reference raises")
                XCTAssertEqual(raster.channels, 1, label)
                XCTAssertEqual(raster.width, want["width"]?.intValue, label)
                XCTAssertEqual(raster.height, want["height"]?.intValue, label)
                XCTAssertEqual(SHA256.hex(raster.pixels), want["sha256"]?.stringValue, "\(label): pixels")
            } catch let error as ImageDecodeError {
                XCTAssertEqual(error.message, want["error"]?.stringValue, label)
            } catch {
                XCTFail("\(label): \(error)")
            }
        }
    }

    func testFixturesMatchReference() throws {
        let manifest = try Repo.json(Self.fixtures + "expected.json")
        let cases = manifest["cases"]?.arrayValue ?? []
        XCTAssertEqual(cases.count, 34)
        for entry in cases {
            let name = entry["name"]?.stringValue ?? "?"
            let source = try Repo.bytes(Self.fixtures + (entry["file"]?.stringValue ?? ""))
            let data = Self.edited(source, entry["edit"])
            if let expected = entry["decode"] { checkDecode(data, expected, name) }
            if let expected = entry["dct"] { checkCoefficients(data, expected, name) }
            if let expected = entry["gray"] { checkGray(data, expected, name) }
        }
    }

    func testDecodeVector() throws {
        let manifest = try Repo.json(Self.fixtures + "expected.json")
        let data = try Repo.bytes("tests/vectors/decode/jpeg-com.jpg")
        guard let vector = manifest["vector"] else { return XCTFail("no vector entry") }
        checkDecode(data, vector["decode"]!, "jpeg-com.jpg")
        checkCoefficients(data, vector["dct"]!, "jpeg-com.jpg")
        checkGray(data, vector["gray"]!, "jpeg-com.jpg")
    }

    func testCoefficientLayout() throws {
        // A 48x40 picture at 4:2:0: 6x5 luma blocks, 3x3 chroma blocks, and the block
        // index runs along rows.
        let data = try Repo.bytes(Self.fixtures + "base-420.jpg")
        let coefficients = try JPEGCodec.readDCT(data)
        XCTAssertEqual(coefficients.components.map(\.blocksWide), [6, 3, 3])
        XCTAssertEqual(coefficients.components.map(\.blocksHigh), [5, 3, 3])
        XCTAssertEqual(coefficients.components[1].quantTable, coefficients.components[2].quantTable)
        XCTAssertNotEqual(coefficients.components[0].quantTable, coefficients.components[1].quantTable)

        // The mean of a block is its first coefficient times the quantizer step over 8.
        let image = try JPEGCodec.decodeImage(data)
        let gray = try JPEGCodec.decodeScaledGray(data, denominator: 1)
        XCTAssertEqual(gray.width, image.width)
        let y = coefficients.components[0]
        for (bx, by) in [(0, 0), (5, 0), (2, 3), (5, 4)] {
            var sum = 0
            for row in 0..<8 {
                for column in 0..<8 { sum += Int(gray.pixels[(by * 8 + row) * gray.width + bx * 8 + column]) }
            }
            let dc = Int(y.blocks[(by * y.blocksWide + bx) * 64]) * Int(y.quantTable[0])
            XCTAssertEqual(Double(sum) / 64, Double(dc) / 8 + 128, accuracy: 1.5, "block \(bx),\(by)")
        }
    }

    func testRowsPastTheScanAreFlat() throws {
        // A raised frame height leaves the picture rows alone and fills the rest.
        let source = try Repo.bytes(Self.fixtures + "base-420.jpg")
        let original = try JPEGCodec.decodeImage(source)
        var tall = source
        let sof = Self.frame(tall).sof
        tall[sof + 5] = 0
        tall[sof + 6] = 200
        let image = try JPEGCodec.decodeImage(tall)
        XCTAssertEqual(image.height, 200)
        let rowBytes = original.width * 3
        // The last picture row blends with the chroma row below it, which now counts as
        // picture; every row above is untouched.
        XCTAssertEqual(
            Array(image.pixels[..<(rowBytes * (original.height - 1))]),
            Array(original.pixels[..<(rowBytes * (original.height - 1))]))
        // Rows 40..<48 are the padding the encoder wrote. The MCU in which the decoder
        // ran out of data (rows 48..<64) holds arbitrary values and its chroma bleeds one
        // row further. Everything below is flat mid-gray.
        XCTAssertFalse(image.pixels[(rowBytes * 48)..<(rowBytes * 64)].allSatisfy { $0 == 128 })
        XCTAssertTrue(image.pixels[(rowBytes * 65)...].allSatisfy { $0 == 128 })

        let small = try JPEGCodec.decodeScaledGray(tall, denominator: 8)
        XCTAssertEqual(small.width, 6)
        XCTAssertEqual(small.height, 25)
        XCTAssertTrue(small.pixels[(6 * 8)...].allSatisfy { $0 == 128 })
    }

    func testErrors() throws {
        let source = try Repo.bytes(Self.fixtures + "base-420.jpg")
        func message(_ data: [UInt8], maxPixels: Int? = nil) -> String? {
            do {
                _ = try JPEGCodec.decodeImage(data, maxPixels: maxPixels)
                return nil
            } catch let error as ImageDecodeError {
                return error.message
            } catch {
                return "\(error)"
            }
        }
        XCTAssertEqual(message([]), "cannot identify image file")
        XCTAssertEqual(message([0xFF, 0xD8]), "cannot identify image file")
        XCTAssertEqual(message(Array("not a jpeg".utf8)), "cannot identify image file")
        XCTAssertNil(message(source))
        XCTAssertNil(message(source, maxPixels: 48 * 40))
        XCTAssertEqual(message(source, maxPixels: 48 * 40 - 1), "image size 48x40 is over the pixel limit")

        let sof = Self.frame(source).sof
        var arithmetic = source
        arithmetic[sof + 1] = 0xC9
        XCTAssertEqual(message(arithmetic), "arithmetic-coded JPEG is not supported")
        var lossless = source
        lossless[sof + 1] = 0xC3
        XCTAssertEqual(message(lossless), "lossless JPEG is not supported")
        XCTAssertThrowsError(try JPEGCodec.readDCT(arithmetic))
        XCTAssertThrowsError(try JPEGCodec.readDCT([]))
        XCTAssertThrowsError(try JPEGCodec.decodeScaledGray(arithmetic, denominator: 8))
    }
}
