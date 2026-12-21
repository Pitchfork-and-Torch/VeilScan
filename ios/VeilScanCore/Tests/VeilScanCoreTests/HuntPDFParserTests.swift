import XCTest

@testable import VeilScanCore

/// PDF syntax, filters, and text decoding against tables recorded from `veilscan.hunt.pdf`.
final class HuntPDFParserTests: XCTestCase {
    static let fixtures = "ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/pdf/"

    private func table(_ name: String) throws -> [[JSONValue]] {
        let doc = try Repo.json(Self.fixtures + "parser.json")
        guard case .object(let o) = doc, case .array(let rows)? = o[name] else {
            XCTFail("missing table \(name)")
            return []
        }
        return rows.map { row in
            if case .array(let cells) = row { return cells }
            return []
        }
    }

    private func bytes(_ cell: JSONValue) -> [UInt8] {
        guard case .string(let text) = cell else { return [] }
        return unhex(text)
    }

    private func unhex(_ text: String) -> [UInt8] {
        let digits = Array(text.utf8)
        var out: [UInt8] = []
        var i = 0
        while i + 1 < digits.count {
            out.append((PDFChar.hexValue(digits[i]) ?? 0) << 4 | (PDFChar.hexValue(digits[i + 1]) ?? 0))
            i += 2
        }
        return out
    }

    private func hex(_ data: [UInt8]) -> String {
        data.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }

    private func optionalHex(_ data: [UInt8]?) -> JSONValue {
        data.map { .string(hex($0)) } ?? .null
    }

    private func int(_ cell: JSONValue) -> Int {
        if case .int(let v) = cell { return v }
        return Int.min
    }

    /// The notation the tables use for a parsed value.
    private func describe(_ value: PDFValue) -> String {
        switch value {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return "i:\(i)"
        case .real(let x): return "r:" + String(repeating: "0", count: 16 - String(x.bitPattern, radix: 16).count)
                + String(x.bitPattern, radix: 16)
        case .name(let raw): return "n:" + hex(raw)
        case .string(let raw):
            return "s:" + PDFText.decode(raw).unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: ".")
        case .ref(let num, let gen): return "R:\(num):\(gen)"
        case .array(let items): return "[" + items.map(describe).joined(separator: ",") + "]"
        case .dict(let d):
            var parts: [String] = []
            for (k, v) in zip(d.keys, d.values) { parts.append(hex(k) + "=" + describe(v)) }
            return "{" + parts.joined(separator: ",") + "}"
        }
    }

    func testLiteralStrings() throws {
        let rows = try table("literal")
        XCTAssertEqual(rows.count, 18)
        for row in rows {
            let source = bytes(row[0])
            let (value, end) = PDFSyntax(source).parseLiteral(0)
            XCTAssertEqual(hex(value), row[1].stringValue, "literal \(row[0])")
            XCTAssertEqual(end, int(row[2]), "literal end \(row[0])")
        }
    }

    func testHexStrings() throws {
        let rows = try table("hex")
        XCTAssertEqual(rows.count, 15)
        for row in rows {
            let (value, end) = PDFSyntax(bytes(row[0])).parseHex(0)
            XCTAssertEqual(hex(value), row[1].stringValue, "hex string \(row[0])")
            XCTAssertEqual(end, int(row[2]), "hex string end \(row[0])")
        }
    }

    func testNames() throws {
        let rows = try table("name")
        XCTAssertEqual(rows.count, 21)
        for row in rows {
            let (value, end) = PDFSyntax(bytes(row[0])).parseName(0)
            XCTAssertEqual(hex(value), row[1].stringValue, "name \(row[0])")
            XCTAssertEqual(end, int(row[2]), "name end \(row[0])")
        }
    }

    /// `int(pair, 16)` accepts more than two hex digits: signs, surrounding space, `0x`.
    /// The whole 65536-entry table is compared by hash.
    func testNameEscapeTable() throws {
        var packed = [UInt8]()
        packed.reserveCapacity(131072)
        for a in 0..<256 {
            for b in 0..<256 {
                if let v = PDFChar.nameEscape(UInt8(a), UInt8(b)) {
                    packed.append(0)
                    packed.append(v)
                } else {
                    packed.append(0xFF)
                    packed.append(0xFF)
                }
            }
        }
        let doc = try Repo.json(Self.fixtures + "parser.json")
        guard case .object(let o) = doc else { return XCTFail("parser.json") }
        XCTAssertEqual(SHA256.hex(packed), o["name_escape_sha256"]?.stringValue)
    }

    func testNumbers() throws {
        let rows = try table("number")
        XCTAssertEqual(rows.count, 33)
        for row in rows {
            let source = bytes(row[0])
            var got = "error"
            var end = 0
            if let (number, j) = try? PDFSyntax(source).parseNumber(0) {
                got = describe(number.value)
                end = j
            }
            XCTAssertEqual(got, row[1].stringValue, "number \(row[0])")
            XCTAssertEqual(end, int(row[2]), "number end \(row[0])")
        }
    }

    /// Python refuses to convert more than 4300 digits.
    func testLongDigitRuns() throws {
        let rows = try table("number_long")
        XCTAssertEqual(rows.count, 5)
        for row in rows {
            let sign = Array((row[0].stringValue ?? "").utf8)
            let digit = Array((row[1].stringValue ?? "").utf8)
            let source = sign + [UInt8](repeating: digit[0], count: int(row[2]))
            var got = "error"
            var end = 0
            if let (number, j) = try? PDFSyntax(source).parseNumber(0) {
                got = SHA256.hex(Array(describe(number.value).utf8))
                end = j
            }
            XCTAssertEqual(got, row[3].stringValue, "digits \(row[1]) x \(row[2])")
            XCTAssertEqual(end, int(row[4]))
        }
    }

    func testValues() throws {
        let rows = try table("value")
        XCTAssertEqual(rows.count, 34)
        for row in rows {
            let source = bytes(row[0])
            var got = "error"
            var end = 0
            if let (value, j) = try? PDFSyntax(source).parseValue(0, depth: 8) {
                got = describe(value)
                end = j
            }
            XCTAssertEqual(got, row[1].stringValue, "value \(String(decoding: source.prefix(60), as: UTF8.self))")
            XCTAssertEqual(end, int(row[2]), "value end \(String(decoding: source.prefix(60), as: UTF8.self))")
        }
    }

    func testDictionaryKeepsInsertionOrder() throws {
        let source = Array("<< /Z 1 /A 2 /M 3 /A 4 /Z 5 >>".utf8)
        let (dict, _) = try PDFSyntax(source).parseDict(0, depth: 8)
        XCTAssertEqual(dict.keys.map { String(decoding: $0, as: UTF8.self) }, ["Z", "A", "M"])
        XCTAssertEqual(dict.values.map(describe), ["i:5", "i:4", "i:3"])

        // Past the size where a hash index takes over, order and replacement still hold.
        var wide = PDFDict()
        for i in 0..<40 { wide.set(Array("K\(i)".utf8), .int(PDFInt(i))) }
        wide.set(Array("K3".utf8), .null)
        XCTAssertEqual(wide.count, 40)
        XCTAssertEqual(String(decoding: wide.keys[3], as: UTF8.self), "K3")
        XCTAssertEqual(describe(wide[Array("K3".utf8)] ?? .bool(true)), "null")
        XCTAssertEqual(describe(wide[Array("K39".utf8)] ?? .null), "i:39")
        XCTAssertNil(wide[Array("K40".utf8)])
    }

    /// Nesting past the recursion limit of the reference interpreter is an error, not a trap.
    func testDeepNestingEndsInAnError() {
        let source = [UInt8](repeating: 0x5B, count: 200_000)
        XCTAssertThrowsError(try PDFSyntax(source).parseValue(0, depth: 8)) { error in
            XCTAssertEqual(error as? PDFPyError, .recursionError)
        }
        let shallow = [UInt8](repeating: 0x5B, count: 400) + [UInt8](repeating: 0x5D, count: 400)
        XCTAssertNoThrow(try PDFSyntax(shallow).parseValue(0, depth: 8))
    }

    func testTextDecoding() throws {
        let rows = try table("text")
        XCTAssertEqual(rows.count, 22)
        for row in rows {
            let raw = bytes(row[0])
            let got = PDFText.decode(raw).unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: ".")
            XCTAssertEqual(got, row[1].stringValue, "text \(row[0])")
            XCTAssertEqual(PDFText.decodesToEmpty(raw), got.isEmpty, "empty \(row[0])")
        }
    }

    private func filtered(_ name: [UInt8], _ data: [UInt8]) -> [UInt8]? {
        var dict = PDFDict()
        dict.set(PDFKey.filter, .name(name))
        return PDFFilters.decode(dict, data)
    }

    func testASCIIHexFilter() throws {
        let rows = try table("asciihex")
        XCTAssertEqual(rows.count, 9)
        for row in rows {
            XCTAssertEqual(optionalHex(filtered(PDFName.asciiHexDecode, bytes(row[0]))), row[1], "hex filter \(row[0])")
        }
    }

    func testASCII85Filter() throws {
        let rows = try table("ascii85")
        XCTAssertEqual(rows.count, 34)
        for row in rows {
            XCTAssertEqual(optionalHex(filtered(PDFName.ascii85Decode, bytes(row[0]))), row[1], "a85 filter \(row[0])")
        }
    }

    func testFilterChainAndUnknownFilter() {
        let plain = Array("hidden stream text, hidden stream text".utf8)
        let packed = PNGWriter.zlibStream(plain)
        var dict = PDFDict()
        dict.set(PDFKey.filter, .array([.name(PDFName.asciiHexDecode), .name(PDFName.flateDecode)]))
        let budget = HuntBudget.load()
        let out = HuntBudget.use(budget) { PDFFilters.decode(dict, Array(hex(packed).utf8) + [0x3E]) }
        XCTAssertEqual(out, plain)
        XCTAssertEqual(budget.inflated, plain.count)

        XCTAssertNil(filtered(Array("LZWDecode".utf8), plain))
        XCTAssertEqual(PDFFilters.decode(PDFDict(), plain), plain)
    }

    func testRowPredictors() throws {
        let rows = try table("rows")
        XCTAssertEqual(rows.count, 28)
        for row in rows {
            let out = PDFFilters.unfilterRows(bytes(row[1]), PDFInt(int(row[0])))
            XCTAssertEqual(optionalHex(out), row[2], "columns \(row[0]) data \(row[1])")
        }
    }

    func testRecurseKind() throws {
        let rows = try table("recurse_kind")
        XCTAssertEqual(rows.count, 18)
        for row in rows {
            XCTAssertEqual(JSONValue.bool(PDFImages.recurseKind(bytes(row[0]))), row[1], "kind \(row[0])")
        }
    }

    func testPNGWriterRoundTrip() throws {
        var state: UInt32 = 12345
        func next() -> UInt8 {
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 24)
        }
        for (width, height, channels) in [(1, 1, 1), (1, 1, 3), (7, 5, 3), (64, 33, 1), (300, 220, 3)] {
            var noise = [UInt8]()
            var flat = [UInt8]()
            var ramp = [UInt8]()
            for i in 0..<(width * height * channels) {
                noise.append(next())
                flat.append(200)
                ramp.append(UInt8(truncatingIfNeeded: i / 3))
            }
            for pixels in [noise, flat, ramp] {
                guard let png = PNGWriter.encode(width: width, height: height, channels: channels, pixels: pixels)
                else {
                    XCTFail("no PNG for \(width)x\(height)x\(channels)")
                    continue
                }
                let image = try PNG.decode(png)
                XCTAssertEqual(image.width, width)
                XCTAssertEqual(image.height, height)
                XCTAssertEqual(image.mode, channels == 1 ? "L" : "RGB")
                XCTAssertEqual(image.pixels, pixels)
            }
        }
        XCTAssertNil(PNGWriter.encode(width: 0, height: 4, channels: 1, pixels: []))
        XCTAssertNil(PNGWriter.encode(width: 2, height: 2, channels: 2, pixels: [UInt8](repeating: 0, count: 8)))
        XCTAssertNil(PNGWriter.encode(width: 2, height: 2, channels: 3, pixels: [UInt8](repeating: 0, count: 11)))
    }

    func testZlibStreamInflates() {
        var data = [UInt8]()
        for i in 0..<70_000 { data.append(UInt8(truncatingIfNeeded: (i * i) >> 5)) }
        for sample in [[], [7], Array(data[0..<300]), data, [UInt8](repeating: 9, count: 100_000)] {
            let packed = PNGWriter.zlibStream(sample)
            let result = Inflate.decode(packed)
            XCTAssertTrue(result.finished)
            XCTAssertFalse(result.failed)
            XCTAssertEqual(result.consumed, packed.count)
            XCTAssertEqual(Inflate.decompress(packed), sample)
        }
    }
}
