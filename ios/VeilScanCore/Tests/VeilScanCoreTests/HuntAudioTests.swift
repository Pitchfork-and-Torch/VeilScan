import Foundation
import XCTest

@testable import VeilScanCore

/// Audio hunt cases. Expected findings, notes, text, and FLAC PCM digests come from the Python reference.
final class HuntAudioTests: XCTestCase {
    private static let fixtureRoot = "ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/audio"

    private func fixture(_ name: String) throws -> [UInt8] {
        try Repo.bytes(Self.fixtureRoot + "/" + name)
    }

    private func manifest() throws -> JSONObject {
        guard case .object(let top) = try Repo.json(Self.fixtureRoot + "/manifest.json") else {
            XCTFail("manifest is not an object")
            return JSONObject()
        }
        return top
    }

    private func passJSON(_ passed: AudioPassResult) -> JSONValue {
        var findings: [JSONValue] = []
        for finding in passed.findings {
            guard case .object(var object) = finding.toJSON() else { continue }
            object["id"] = nil
            findings.append(.object(object))
        }
        var out = JSONObject()
        out["findings"] = .array(findings)
        out["notes"] = JSONValue(passed.notes)
        return .object(out)
    }

    private func expectedPass(_ record: JSONValue) -> JSONValue {
        guard case .object(let object) = record else { return .null }
        var out = JSONObject()
        out["findings"] = object["findings"]
        out["notes"] = object["notes"]
        return .object(out)
    }

    func testFixturePassesMatchReference() throws {
        let top = try manifest()
        guard case .object(let passes)? = top["passes"] else {
            return XCTFail("passes missing")
        }
        XCTAssertGreaterThanOrEqual(passes.keys.count, 20)
        for name in passes.keys {
            guard case .object(let record)? = passes[name], case .string(let kind)? = record["kind"] else {
                XCTFail("bad record \(name)")
                continue
            }
            let data = try fixture(name)
            let passed: AudioPassResult
            if kind == "wav" {
                passed = AudioHunt.run(data, flags: .default)
            } else {
                passed = AudioHunt.runCompressed(data, kind: kind, flags: .default)
            }
            XCTAssertEqual(
                passJSON(passed).serialized(indent: nil, ensureASCII: true),
                expectedPass(.object(record)).serialized(indent: nil, ensureASCII: true),
                name)
        }
    }

    func testStopOnFlagKeepsTheTextHit() throws {
        let data = try fixture("info-utf16.wav")
        let passed = AudioHunt.run(data, flags: .default, stopOnFlag: true)
        XCTAssertEqual(passed.findings.count, 1)
        XCTAssertEqual(passed.findings[0].method, "info:ICMT")
        XCTAssertEqual(passed.findings[0].text, "FLAG{wav-info-utf16}")
        XCTAssertTrue(passed.notes.isEmpty)
    }

    func testDeepWalkStillFindsTheLowBit() throws {
        let data = try fixture("lsb16.wav")
        let passed = AudioHunt.run(data, flags: .default, deep: true)
        XCTAssertTrue(passed.findings.contains { $0.flagHit && ($0.extra["flags"] != nil) })
        XCTAssertTrue(passed.findings.contains { $0.text?.contains("FLAG{wav-pcm16-lsb}") == true })
    }

    func testNonWaveIsEmpty() {
        let passed = AudioHunt.run(Array("not a wave".utf8), flags: .default)
        XCTAssertTrue(passed.findings.isEmpty)
        XCTAssertTrue(passed.notes.isEmpty)
    }

    func testUnknownCompressedKindIsEmpty() throws {
        let passed = AudioHunt.runCompressed(try fixture("id3.mp3"), kind: "ogg", flags: .default)
        XCTAssertTrue(passed.findings.isEmpty)
        XCTAssertTrue(passed.notes.isEmpty)
    }

    func testTextDecodersMatchReference() throws {
        let top = try manifest()
        guard case .object(let text)? = top["text"] else { return XCTFail("text missing") }
        guard case .array(let info)? = text["info"], case .array(let ixml)? = text["ixml"],
            case .array(let visible)? = text["visible"]
        else { return XCTFail("text cases missing") }
        for item in info {
            guard case .object(let row) = item, case .string(let hex)? = row["hex"],
                case .string(let want)? = row["text"]
            else { return XCTFail("info row") }
            XCTAssertEqual(AudioText.infoText(unhex(hex)), want, hex)
        }
        for item in ixml {
            guard case .object(let row) = item, case .string(let hex)? = row["hex"],
                case .string(let want)? = row["text"]
            else { return XCTFail("ixml row") }
            XCTAssertEqual(AudioText.ixmlText(unhex(hex)), want, hex)
        }
        for item in visible {
            guard case .object(let row) = item, case .string(let xml)? = row["xml"],
                case .string(let method)? = row["method"], case .string(let want)? = row["text"]
            else { return XCTFail("visible row") }
            let got = AudioXML.visible(xml)
            XCTAssertEqual(got.method, method, xml)
            XCTAssertEqual(got.text, want, xml)
        }
    }

    func testID3AndCommentTextsMatchReference() throws {
        let top = try manifest()
        guard case .array(let id3)? = top["id3"], case .array(let comments)? = top["comments"] else {
            return XCTFail("metadata cases missing")
        }
        for item in id3 {
            guard case .object(let row) = item, case .string(let file)? = row["file"],
                case .array(let texts)? = row["texts"]
            else { return XCTFail("id3 row") }
            let want = texts.compactMap { value -> String? in
                if case .string(let s) = value { return s }
                return nil
            }
            XCTAssertEqual(CompressedAudio.id3Texts(try fixture(file)), want, file)
        }
        for item in comments {
            guard case .object(let row) = item, case .string(let file)? = row["file"],
                case .array(let texts)? = row["texts"]
            else { return XCTFail("comment row") }
            let want = texts.compactMap { value -> String? in
                if case .string(let s) = value { return s }
                return nil
            }
            XCTAssertEqual(CompressedAudio.flacCommentTexts(try fixture(file)), want, file)
        }
    }

    func testFLACDecodeMatchesRecordedPCM() throws {
        let top = try manifest()
        guard case .object(let flac)? = top["flac"] else { return XCTFail("flac missing") }
        for name in flac.keys {
            guard case .object(let row)? = flac[name] else { return XCTFail(name) }
            let decoded = FLACDecoder.decode(try fixture(name))
            if case .string? = row["error"] {
                XCTAssertNil(decoded, name)
                continue
            }
            guard case .int(let channels)? = row["channels"], case .int(let rate)? = row["sample_rate"],
                case .int(let samples)? = row["samples"], case .string(let sha)? = row["sha256"]
            else { return XCTFail("hash row \(name)") }
            guard let decoded else { return XCTFail("decode failed \(name)") }
            XCTAssertEqual(decoded.channels, channels, name)
            XCTAssertEqual(decoded.sampleRate, rate, name)
            XCTAssertEqual(decoded.samples.count, samples, name)
            var raw = [UInt8]()
            raw.reserveCapacity(decoded.samples.count * 2)
            for s in decoded.samples {
                let u = UInt16(bitPattern: s)
                raw.append(UInt8(u & 0xFF))
                raw.append(UInt8(u >> 8))
            }
            XCTAssertEqual(SHA256.hex(raw), sha, name)
        }
    }

    func testDecodeVectorNote() throws {
        let data = try Repo.bytes("tests/vectors/decode/wav-info-note.wav")
        let passed = AudioHunt.run(data, flags: .default)
        XCTAssertEqual(passed.findings.count, 1)
        XCTAssertEqual(passed.findings[0].method, "info:ICMT")
        XCTAssertEqual(passed.findings[0].flagHit, false)
        XCTAssertEqual(passed.findings[0].text, "a note in the wave header")
    }

    func testRecognizerHookReadsThePreparedLine() throws {
        let previous = Platform.hooks
        defer { Platform.hooks = previous }
        Platform.hooks.recognizeText = { image in
            XCTAssertEqual(image.channels, 1)
            XCTAssertGreaterThan(image.width, 16)
            return "FLAG{SPEC-INK}\n"
        }
        // A silent buffer has no ink, so the hook is not asked and nothing is reported.
        let silent = AudioHunt.run(try fixture("trunc-data.wav"), flags: .default)
        XCTAssertFalse(silent.findings.contains { $0.method == "spectrogram-ocr" })

        let tone = AudioHunt.run(try fixture("tone.wav"), flags: .default)
        XCTAssertTrue(tone.findings.contains { $0.method == "spectrogram-ocr" && $0.text == "FLAG{SPEC-INK}" })
    }

    func testMP3HookFeedsTheSampleWalk() throws {
        let previous = Platform.hooks
        defer { Platform.hooks = previous }
        // 16-bit mono silence with FLAG{hook} in the low bit, MSB first.
        let flag = Array("FLAG{hook-mp3}".utf8) + [0]
        var samples = [Int16](repeating: 0, count: flag.count * 8 + 16)
        var bit = 0
        for byte in flag {
            for shift in stride(from: 7, through: 0, by: -1) {
                samples[bit] = Int16((byte >> shift) & 1)
                bit += 1
            }
        }
        Platform.hooks.decodeAudio = { _, kind in
            guard kind == "mp3" else { return nil }
            return PCMAudio(samples: samples, channels: 1, sampleRate: 8000)
        }
        let passed = AudioHunt.runCompressed([0xFF, 0xFB, 0x90, 0x00], kind: "mp3", flags: .default)
        XCTAssertTrue(passed.notes.contains("MP3 PCM is the lossy decode. Sample LSB is not preserved by a normal encode."))
        XCTAssertTrue(passed.findings.contains { $0.flagHit && $0.text?.contains("FLAG{hook-mp3}") == true })

        Platform.hooks.decodeAudio = { _, _ in nil }
        let failed = AudioHunt.runCompressed(try fixture("id3.mp3"), kind: "mp3", flags: .default)
        XCTAssertTrue(failed.notes.contains("PCM decode failed (DecodeError). Metadata was still read."))
        XCTAssertTrue(failed.findings.contains { $0.method == "id3" })
    }

    private func unhex(_ s: String) -> [UInt8] {
        var out = [UInt8]()
        var hi: UInt8 = 0
        var odd = false
        for c in s.utf8 {
            let v: UInt8
            if c >= 48 && c <= 57 { v = c - 48 } else if c >= 97 && c <= 102 { v = c - 87 } else { v = c - 55 }
            if odd { out.append((hi << 4) | v) } else { hi = v }
            odd.toggle()
        }
        return out
    }
}
