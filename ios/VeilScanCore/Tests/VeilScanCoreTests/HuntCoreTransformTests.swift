import Foundation
import XCTest

@testable import VeilScanCore

/// Layered decode: encodings stacked on a payload, and no flags minted from noise.
final class HuntCoreTransformTests: XCTestCase {
    let cre = FlagPattern.default

    func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    func base64(_ data: [UInt8]) -> [UInt8] { Array(Data(data).base64EncodedString().utf8) }

    func hex(_ data: [UInt8]) -> [UInt8] { Array(data.hexString().utf8) }

    func base32(_ data: [UInt8]) -> [UInt8] {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        var out: [UInt8] = []
        var i = 0
        while i < data.count {
            var group = [UInt8](repeating: 0, count: 5)
            let n = min(5, data.count - i)
            for k in 0..<n { group[k] = data[i + k] }
            var acc: UInt64 = 0
            for b in group { acc = acc << 8 | UInt64(b) }
            let keep = [0, 2, 4, 5, 7, 8][n]
            for k in 0..<8 {
                out.append(k < keep ? alphabet[Int(acc >> UInt64(35 - 5 * k)) & 31] : 0x3D)
            }
            i += 5
        }
        return out
    }

    /// A small generator with a fixed sequence, so the noise cases are the same on every run.
    struct Noise {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state >> 33
        }
        mutating func bytes(_ n: Int) -> [UInt8] {
            (0..<n).map { _ in UInt8(truncatingIfNeeded: next()) }
        }
    }

    // Texts and chains recorded from the reference: `gym_plants.encode_text("FLAG{ladder-<how>}", how)`.
    static let encoded: [(how: String, text: String, chain: [String])] = [
        ("base64", #"RkxBR3tsYWRkZXItYmFzZTY0fQ=="#, ["base64"]),
        ("base64-twice", #"Umt4QlIzdHNZV1JrWlhJdFltRnpaVFkwTFhSM2FXTmxmUT09"#, ["base64", "base64"]),
        ("base32", #"IZGECR33NRQWIZDFOIWWEYLTMUZTE7I="#, ["base32"]),
        ("base85", #"Mod9Rdu(B3WMy(KVqtS-I5m9"#, ["base85"]),
        ("hex", #"464c41477b6c61646465722d6865787d"#, ["hex"]),
        (
            "binary",
            "01000110 01001100 01000001 01000111 01111011 01101100 01100001 01100100 01100100 01100101 01110010 "
                + "00101101 01100010 01101001 01101110 01100001 01110010 01111001 01111101",
            ["binary"]
        ),
        ("decimal", #"70 76 65 71 123 108 97 100 100 101 114 45 100 101 99 105 109 97 108 125"#, ["decimal"]),
        ("url", #"%46%4C%41%47%7B%6C%61%64%64%65%72%2D%75%72%6C%7D"#, ["url"]),
        ("rot13", #"SYNT{ynqqre-ebg13}"#, ["rot13"]),
        ("rot47", #"u{pvL=2556C\C@EcfN"#, ["rot47"]),
        ("reversed", #"}desrever-reddal{GALF"#, ["reverse"]),
    ]

    func testLadderDecodesEachEncoding() {
        for row in HuntCoreTransformTests.encoded {
            let flag = "FLAG{ladder-\(row.how)}"
            XCTAssertFalse(row.text.contains(flag))
            let found = HuntTransforms.ladder(bytes(row.text), cre)
            let best = found.first { $0.flags.contains(flag) }
            XCTAssertEqual(best?.chain, row.chain, row.how)
        }
    }

    func testThreeLayerChainAndDepthLimit() {
        let flag = "FLAG{three-layers}"
        let three = base64(hex(base32(bytes(flag))))
        let found = HuntTransforms.ladder(three, cre)
        XCTAssertTrue(found.contains { $0.flags.contains(flag) && $0.chain == ["base64", "hex", "base32"] })
        let four = base64(three)
        XCTAssertFalse(HuntTransforms.ladder(four, cre).contains { $0.flags.contains(flag) })
        XCTAssertTrue(HuntTransforms.ladder(four, cre, maxDepth: 4).contains { $0.flags.contains(flag) })
    }

    func testLadderMintsNothingFromNoise() {
        var noise = Noise(state: 99)
        for _ in 0..<60 {
            let raw = noise.bytes(8 + Int(noise.next() % 392))
            XCTAssertTrue(HuntTransforms.ladder(raw, cre).isEmpty)
            XCTAssertTrue(HuntTransforms.ladder(base64(raw), cre).isEmpty)
            XCTAssertTrue(HuntTransforms.ladder(hex(raw), cre).isEmpty)
        }
        let words = bytes(String(repeating: "the quick brown fox jumps over the lazy dog and keeps running ", count: 4))
        XCTAssertTrue(HuntTransforms.ladder(words, cre).isEmpty)
    }

    func testLadderNodeCapBoundsWork() {
        let text = base64([UInt8](repeating: 0x78, count: 3000))
        XCTAssertLessThanOrEqual(HuntTransforms.ladder(text, cre, maxNodes: 4).count, 4)
    }

    func testDecodedFileIsReturnedForANestedHunt() {
        let inner = HuntFixtures.png(width: 4, height: 4)
        let found = HuntTransforms.ladder(base64(inner), cre)
        XCTAssertTrue(found.contains { $0.data == inner && $0.flags.isEmpty })
    }

    func testXorScanFindsSingleByteKey() {
        let flag = "FLAG{xor-key}"
        let enc = bytes("prefix \(flag) suffix").map { $0 ^ 0x37 }
        XCTAssertEqual(enc.find(bytes(flag)), -1)
        let found = HuntTransforms.xorScan(enc, cre)
        XCTAssertEqual(found.filter { $0.flags.contains(flag) }.map { $0.chain }, [["xor:0x37"]])
        var noise = Noise(state: 5)
        XCTAssertTrue(HuntTransforms.xorScan(noise.bytes(65536), cre).isEmpty)
    }

    func testCustomFlagPatternReachesTheLadder() throws {
        let text = base64(bytes("EVENT{custom-prefix}"))
        XCTAssertTrue(HuntTransforms.ladder(text, cre).isEmpty)
        let custom = try FlagPattern.compile(#"EVENT\{[^}]+\}"#)
        XCTAssertEqual(HuntTransforms.ladder(text, custom).first?.flags, ["EVENT{custom-prefix}"])
    }

    func testEncodedShapeGate() {
        XCTAssertTrue(HuntTransforms.encodedShape(String(decoding: base64(bytes("FLAG{shape-gate-base64}")), as: UTF8.self)))
        XCTAssertTrue(HuntTransforms.encodedShape(bytes("FLAG{shape-gate-hex}").hexString()))
        XCTAssertTrue(HuntTransforms.encodedShape(String(decoding: base32(bytes("FLAG{shape-gate-b32}x")), as: UTF8.self)))
        XCTAssertFalse(HuntTransforms.encodedShape("Photoshop"))
        XCTAssertFalse(HuntTransforms.encodedShape("abcdefghijklmnopqrstuvwxyz"))
        // The reference patterns end in `$`, which lets one final line feed through.
        XCTAssertTrue(HuntTransforms.encodedShape("RkxBR3tzaGFwZS1nYXRlLW5sfQ=\n"))
    }

    /// Decoder outputs recorded from the reference for inputs that sit on the edges of each
    /// alphabet: padding, separators, stray bytes, and truncation.
    func testDecodersMatchRecordedVectors() throws {
        let doc = try Repo.json("ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/hunt/transform_vectors.json")
        guard case .array(let rows) = doc else { return XCTFail("fixture shape") }
        XCTAssertGreaterThan(rows.count, 200)
        func pairs(_ rows: [(String, [UInt8])]) -> JSONValue {
            .array(rows.map { .array([.string($0.0), .string($0.1.hexString())]) })
        }
        for row in rows {
            guard case .object(let o) = row, case .string(let input)? = o["in"] else { return XCTFail("row shape") }
            let raw = HuntFixtures.unhex(input)
            XCTAssertEqual(pairs(HuntTransforms.structural(raw)), o["structural"], input)
            XCTAssertEqual(pairs(HuntTransforms.tokens(raw)), o["tokens"], input)
            let ladder = HuntTransforms.ladder(raw, cre).map { hit -> JSONValue in
                .array([.string(hit.data.hexString()), JSONValue(hit.chain), JSONValue(hit.flags)])
            }
            XCTAssertEqual(JSONValue.array(ladder), o["ladder"], input)
            XCTAssertEqual(JSONValue.bool(HuntTransforms.encodedShape(raw.latin1String())), o["shape"], input)
        }
    }
}
