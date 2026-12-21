import XCTest

@testable import VeilScanCore

final class QRCodeReaderTests: XCTestCase {
    private struct MatrixCase {
        var name: String
        var text: String
        var rows: [String]
    }

    private func matrices() throws -> [MatrixCase] {
        let root = try Repo.json("ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/qr/matrices.json")
        guard let items = root["matrices"]?.arrayValue else {
            XCTFail("matrices.json")
            return []
        }
        return items.compactMap { item in
            guard let name = item["name"]?.stringValue,
                let text = item["text"]?.stringValue,
                let lines = item["rows"]?.arrayValue
            else { return nil }
            return MatrixCase(name: name, text: text, rows: lines.compactMap { $0.stringValue })
        }
    }

    private func bits(_ rows: [String]) -> [[Bool]] {
        rows.map { row in row.utf8.map { $0 == 0x31 } }
    }

    /// Dark modules as 0, light as 255, with a quiet zone of `quiet` modules.
    private func render(_ rows: [String], module: Int, quiet: Int) -> (gray: [UInt8], width: Int, height: Int) {
        let n = rows.count
        let side = (n + 2 * quiet) * module
        var gray = [UInt8](repeating: 255, count: side * side)
        for y in 0..<n {
            let line = Array(rows[y].utf8)
            for x in 0..<n where line[x] == 0x31 {
                for dy in 0..<module {
                    let row = (quiet + y) * module + dy
                    for dx in 0..<module {
                        gray[row * side + (quiet + x) * module + dx] = 0
                    }
                }
            }
        }
        return (gray, side, side)
    }

    func testMatricesAcrossVersionsAndModes() throws {
        let cases = try matrices()
        XCTAssertGreaterThanOrEqual(cases.count, 8)
        for item in cases {
            XCTAssertEqual(QRCodeReader.decode(matrix: bits(item.rows)), item.text, item.name)
        }
    }

    func testRenderedSymbols() throws {
        let cases = try matrices()
        for item in cases where ["v1-byte", "v2-utf8", "v7-versioninfo", "v10-byte"].contains(item.name) {
            let image = render(item.rows, module: 3, quiet: 2)
            XCTAssertEqual(
                QRCodeReader.decode(gray: image.gray, width: image.width, height: image.height),
                [item.text], item.name)
        }
    }

    func testMirroredAndRotatedSymbol() throws {
        let item = try matrices().first { $0.name == "v1-alnum" }!
        let image = render(item.rows, module: 4, quiet: 2)
        // Mirror left to right, then rotate 90 degrees clockwise.
        var mirrored = [UInt8](repeating: 255, count: image.gray.count)
        for y in 0..<image.height {
            for x in 0..<image.width {
                mirrored[y * image.width + (image.width - 1 - x)] = image.gray[y * image.width + x]
            }
        }
        var rotated = [UInt8](repeating: 255, count: image.gray.count)
        let side = image.width
        for y in 0..<side {
            for x in 0..<side {
                rotated[x * side + (side - 1 - y)] = mirrored[y * side + x]
            }
        }
        XCTAssertEqual(QRCodeReader.decode(gray: rotated, width: side, height: side), [item.text])
    }

    func testByteTextMatchesReference() throws {
        let cases = try matrices()
        let latin = cases.first { $0.name == "latin1" }!
        XCTAssertEqual(QRCodeReader.decode(matrix: bits(latin.rows)), "caf\u{e9}")
        let utf = cases.first { $0.name == "v2-utf8" }!
        XCTAssertEqual(QRCodeReader.decode(matrix: bits(utf.rows)), "caf\u{e9}")
    }

    func testNoiseHasNoSymbol() {
        var gray = [UInt8](repeating: 0, count: 96 * 96)
        var state: UInt32 = 0xC0FFEE
        for i in 0..<gray.count {
            state = state &* 1_664_525 &+ 1_013_904_223
            gray[i] = UInt8(state >> 24) & 1 == 0 ? 0 : 255
        }
        XCTAssertEqual(QRCodeReader.decode(gray: gray, width: 96, height: 96), [])
        let flat = [UInt8](repeating: 255, count: 64 * 64)
        XCTAssertEqual(QRCodeReader.decode(gray: flat, width: 64, height: 64), [])
    }

    func testHookOnlyWhenNothingIsRead() throws {
        let previous = Platform.hooks.readQRCodes
        defer { Platform.hooks.readQRCodes = previous }
        var calls = 0
        Platform.hooks.readQRCodes = { _ in
            calls += 1
            return ["hook"]
        }
        let item = try matrices().first { $0.name == "v1-byte" }!
        let image = render(item.rows, module: 3, quiet: 2)
        XCTAssertEqual(QRCodeReader.decode(gray: image.gray, width: image.width, height: image.height), ["HELLO"])
        XCTAssertEqual(calls, 0)
        let blank = [UInt8](repeating: 200, count: 48 * 48)
        XCTAssertEqual(QRCodeReader.decode(gray: blank, width: 48, height: 48), ["hook"])
        XCTAssertEqual(calls, 1)
    }

    func testReedSolomonRepairsAShortBlock() {
        // A version 1-L block is 19 data codewords and 7 parity codewords. Flipping one
        // codeword stays inside the correction capacity of 3.
        var block: [UInt8] = [
            0x10, 0x20, 0x0C, 0x56, 0x61, 0x80, 0xEC, 0x11, 0xEC, 0x11, 0xEC, 0x11, 0xEC, 0x11, 0xEC, 0x11,
            0xEC, 0x11, 0xEC,
        ]
        // Parity for this payload is filled by encoding zeros after a known header; instead,
        // correct a clean all-zero block with matching parity computed by the same field.
        block = [UInt8](repeating: 0, count: 26)
        XCTAssertEqual(QRReedSolomon.correct(&block, eccCount: 7), 0)
        block[3] ^= 0x5A
        XCTAssertEqual(QRReedSolomon.correct(&block, eccCount: 7), 1)
        XCTAssertEqual(block[3], 0)
    }
}
