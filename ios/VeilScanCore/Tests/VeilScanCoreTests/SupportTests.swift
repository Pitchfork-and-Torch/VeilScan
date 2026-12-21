import XCTest

@testable import VeilScanCore

final class SupportTests: XCTestCase {
    func testChecksums() {
        XCTAssertEqual(CRC32.checksum(Array("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(Adler32.checksum(Array("Wikipedia".utf8)), 0x11E6_0398)
        XCTAssertEqual(
            SHA256.hex(Array("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256.hex([]), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        var streaming = SHA256()
        let block = [UInt8](repeating: 0x61, count: 1000)
        for _ in 0..<1000 { streaming.update(block) }
        XCTAssertEqual(
            streaming.finalize().hexString(), "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    func testInflateMatchesZlib() {
        let stream: [UInt8] = [
            0x78, 0xDA, 0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x57, 0xC8, 0x40, 0x27, 0x01, 0x68, 0x03, 0x08, 0xB1,
        ]
        let text = Array("hello hello hello hello".utf8)
        XCTAssertEqual(Inflate.decompress(stream), text)

        // Bytes after the end of the stream are ignored, and the stream length is reported.
        let padded = Inflate.decode(stream + [1, 2, 3])
        XCTAssertTrue(padded.finished)
        XCTAssertEqual(padded.consumed, stream.count)

        // A cut stream is not an error, it is just not finished.
        let cut = Inflate.decode(Array(stream.dropLast(3)))
        XCTAssertFalse(cut.finished)
        XCTAssertFalse(cut.failed)

        // A wrong checksum is an error.
        var damaged = stream
        damaged[damaged.count - 1] ^= 1
        XCTAssertTrue(Inflate.decode(damaged).failed)
    }

    func testInflateCap() {
        let stream: [UInt8] = [
            0x78, 0xDA, 0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x57, 0xC8, 0x40, 0x27, 0x01, 0x68, 0x03, 0x08, 0xB1,
        ]
        XCTAssertEqual(inflateCapped(stream, limit: 23).output?.count, 23)
        XCTAssertFalse(inflateCapped(stream, limit: 23).capped)
        XCTAssertNil(inflateCapped(stream, limit: 22).output)
        XCTAssertTrue(inflateCapped(stream, limit: 22).capped)
        XCTAssertTrue(inflateCapped(stream, limit: 0).capped)
        XCTAssertFalse(inflateCapped([0x78, 0x9C, 0xFF, 0xFF], limit: 100).capped)
        XCTAssertNil(inflateCapped([0x78, 0x9C, 0xFF, 0xFF], limit: 100).output)
    }

    func testBoundedInflateLeavesANamedNote() {
        let stream: [UInt8] = [
            0x78, 0xDA, 0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x57, 0xC8, 0x40, 0x27, 0x01, 0x68, 0x03, 0x08, 0xB1,
        ]
        var limits = HuntLimits()
        limits.maxInflateBytes = 10
        let budget = HuntBudget(limits: limits)
        XCTAssertNil(boundedInflate(stream, budget: budget, what: "test stream"))
        XCTAssertFalse(budget.complete)
        XCTAssertEqual(budget.notes(), ["budget: test stream skipped (inflate cap 10 bytes per stream)"])

        let roomy = HuntBudget()
        XCTAssertEqual(boundedInflate(stream, budget: roomy)?.count, 23)
        XCTAssertEqual(roomy.inflated, 23)
        XCTAssertTrue(roomy.complete)
    }

    func testFloatReprMatchesPython() {
        let cases: [(Double, String)] = [
            (0.1, "0.1"), (1e-05, "1e-05"), (123456789.0, "123456789.0"), (1e16, "1e+16"), (1.5e-7, "1.5e-07"),
            (0.000123, "0.000123"), (1e22, "1e+22"), (5e-324, "5e-324"),
            (1.7976931348623157e308, "1.7976931348623157e+308"), (2.5, "2.5"), (100.0, "100.0"),
            (9007199254740993.0, "9007199254740992.0"), (0.30000000000000004, "0.30000000000000004"),
            (1234567890123456.0, "1234567890123456.0"), (12345678901234567.0, "1.2345678901234568e+16"),
            (0.0, "0.0"), (-0.0, "-0.0"), (-2.5, "-2.5"),
        ]
        for (value, want) in cases {
            XCTAssertEqual(PyFormat.repr(value), want)
        }
        XCTAssertEqual(PyFormat.round(0.6697295, 6), 0.669729)
        XCTAssertEqual(PyFormat.round(2.675, 2), 2.67)
        XCTAssertEqual(PyFormat.round(1.0000005, 6), 1.000001)
        XCTAssertEqual(PyFormat.fixed(0.48, 2), "0.48")
    }

    func testJSONWritesLikePython() throws {
        var obj = JSONObject()
        obj["a"] = [1, 2.0, "x\u{e9}\n", nil, true]
        obj["b"] = .object(JSONObject())
        let want = "{\n  \"a\": [\n    1,\n    2.0,\n    \"x\\u00e9\\n\",\n    null,\n    true\n  ],\n  \"b\": {}\n}"
        XCTAssertEqual(JSONValue.object(obj).serialized(indent: 2, ensureASCII: true), want)

        var flat = JSONObject()
        flat["a"] = [1, 2.0, "x\u{e9}\u{1F600}"]
        flat["b"] = .object(JSONObject())
        flat["c"] = []
        XCTAssertEqual(
            JSONValue.object(flat).serialized(indent: nil, ensureASCII: true),
            "{\"a\": [1, 2.0, \"x\\u00e9\\ud83d\\ude00\"], \"b\": {}, \"c\": []}")

        let parsed = try JSONValue.parse(want)
        XCTAssertEqual(parsed, .object(obj))
        XCTAssertEqual(parsed.objectValue?.keys, ["a", "b"])
        XCTAssertEqual(
            try JSONValue.parse("\"\\ud83d\\ude00\""), .string("\u{1F600}"))
    }

    func testPythonStringPredicates() {
        XCTAssertTrue("plain text 123".pyIsPrintable)
        XCTAssertFalse("tab\there".pyIsPrintable)
        XCTAssertFalse("nbsp\u{a0}".pyIsPrintable)
        XCTAssertTrue("caf\u{e9}".pyIsPrintable)
        XCTAssertEqual("  x y \n".pyStrip(), "x y")
        XCTAssertEqual("a\u{1F600}b".pyLen, 3)
        XCTAssertEqual("a\u{1F600}b".pyPrefix(2), "a\u{1F600}")
    }

    func testFlagPattern() throws {
        let p = FlagPattern.default
        XCTAssertEqual(p.findFlags("x FLAG{one} y flag{two} FLAG{one}"), ["FLAG{one}", "flag{two}"])
        XCTAssertEqual(p.findFlags("picoCTF{abc} HTB{d} thm{e}"), ["picoCTF{abc}", "HTB{d}", "thm{e}"])
        XCTAssertEqual(p.findFlags("FLAG{}"), [])
        XCTAssertEqual(p.findFlags("FLAG{a\nb}"), [])
        XCTAssertEqual(p.findFlags("FLAG{caf\u{e9}}"), [])
        XCTAssertTrue(p.mayHoldFlag(Array("..Flag{".utf8)))
        XCTAssertFalse(p.mayHoldFlag(Array("flag without a brace".utf8)))
        XCTAssertFalse(p.mayHoldFlag(Array("{nothing}".utf8)))
        XCTAssertEqual(p.findFlags(bytes: Array("\u{0}\u{0}CTF{bytes}".utf8) + [0xFF]), ["CTF{bytes}"])
        XCTAssertEqual(p.findFlags("p\u{131}coCTF{x} P\u{130}COCTF{y} picoctf{z}"), ["picoctf{z}"])
        let custom = try FlagPattern.compile("KEY-[0-9]+")
        XCTAssertEqual(custom.findFlags("key-12 KEY-7"), ["key-12", "KEY-7"])
    }

    func testHuntResultStatusCountsHitsOnly() {
        var result = HuntResult()
        var info = HuntFinding(family: "jpeg", method: "app0", confidence: 0.5, evidence: "JFIF")
        info.tier = HuntSchema.tierInfo
        result.findings = [info]
        XCTAssertEqual(result.status(), "empty")
        XCTAssertEqual(result.summary(), "no flags  no extract hits")
        result.findings.append(HuntFinding(family: "png", method: "text", confidence: 0.9, evidence: "tEXt"))
        XCTAssertEqual(result.status(), "findings")
        XCTAssertEqual(result.summary(), "1 findings  no FLAG{}")
        result.flags = ["FLAG{x}"]
        XCTAssertEqual(result.status(), "flags")
        XCTAssertEqual(result.toJSON()["hit_count"], .int(1))
        XCTAssertEqual(result.toJSON()["info_count"], .int(1))
    }
}

final class PNGTests: XCTestCase {
    func testSpecimenPixelsMatchTheReferenceDecoder() throws {
        let image = try PNG.decode(try Repo.bytes("examples/specimen-hello.png"))
        XCTAssertEqual(image.mode, "RGB")
        XCTAssertEqual(image.width, 960)
        XCTAssertEqual(image.height, 540)
        // SHA-256 of the RGB bytes as decoded by the reference engine.
        XCTAssertEqual(
            SHA256.hex(image.rgb().pixels), "6b877852dfbe93243e6e15994007941a556a78c0663861091b1d55d4b7e43235")
    }

    func testEveryDecodeVectorPNGOpens() throws {
        let dir = Repo.url("tests/vectors/decode")
        let names = try FileManager.default.subpathsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".png") }
        XCTAssertFalse(names.isEmpty)
        for name in names {
            let data = [UInt8](try Data(contentsOf: dir.appendingPathComponent(name)))
            let image = try PNG.decode(data)
            XCTAssertEqual(image.rgb().pixels.count, image.width * image.height * 3, name)
        }
    }

    func testDamagedFilesAreRefused() throws {
        var data = try Repo.bytes("examples/specimen-hello.png")
        XCTAssertThrowsError(try PNG.decode(Array(data.prefix(4000))))
        XCTAssertNoThrow(try PNG.decode(Array(data.prefix(4000)), options: PNG.Options(allowTruncated: true)))
        data[20] ^= 0x01
        XCTAssertThrowsError(try PNG.decode(data))
        XCTAssertThrowsError(try PNG.decode([1, 2, 3]))
    }
}
