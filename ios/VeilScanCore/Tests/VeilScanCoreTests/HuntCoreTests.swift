import Foundation
import XCTest

@testable import VeilScanCore

/// Small carriers built byte by byte.
enum HuntFixtures {
    static let dir = "ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/hunt/"

    static func unhex(_ text: String) -> [UInt8] {
        var out: [UInt8] = []
        var high: UInt8?
        for c in text.utf8 {
            let v: UInt8 = c <= 0x39 ? c - 0x30 : (c | 0x20) - 0x61 + 10
            if let h = high {
                out.append(h << 4 | v)
                high = nil
            } else {
                high = v
            }
        }
        return out
    }

    static func be32(_ v: Int) -> [UInt8] {
        [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
    }

    static func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }

    static func le32(_ v: Int) -> [UInt8] { le16(v & 0xFFFF) + le16(v >> 16 & 0xFFFF) }

    /// Raw DEFLATE, one fixed-Huffman block of literals. The input bytes do not show in the output.
    static func deflate(_ data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var acc: UInt32 = 0
        var bits = 0
        func put(_ value: UInt32, _ count: Int, reversed: Bool) {
            for k in 0..<count {
                let bit = reversed ? (value >> UInt32(count - 1 - k)) & 1 : (value >> UInt32(k)) & 1
                acc |= bit << UInt32(bits)
                bits += 1
                if bits == 8 {
                    out.append(UInt8(acc))
                    acc = 0
                    bits = 0
                }
            }
        }
        put(1, 1, reversed: false)
        put(1, 2, reversed: false)
        for b in data {
            if b < 144 {
                put(0x30 + UInt32(b), 8, reversed: true)
            } else {
                put(0x190 + UInt32(b) - 144, 9, reversed: true)
            }
        }
        put(0, 7, reversed: true)
        if bits > 0 { out.append(UInt8(acc)) }
        return out
    }

    static func zlib(_ data: [UInt8]) -> [UInt8] {
        [0x78, 0x9C] + deflate(data) + be32(Int(Adler32.checksum(data)))
    }

    static func gzip(_ data: [UInt8]) -> [UInt8] {
        [0x1F, 0x8B, 0x08, 0, 0, 0, 0, 0, 0, 0xFF] + deflate(data) + le32(Int(CRC32.checksum(data)))
            + le32(data.count)
    }

    static func pngChunk(_ tag: String, _ body: [UInt8]) -> [UInt8] {
        let typed = Array(tag.utf8) + body
        return be32(body.count) + typed + be32(Int(CRC32.checksum(typed)))
    }

    /// An 8-bit RGB PNG. `extra` chunks go before IEND.
    static func png(width: Int = 8, height: Int = 8, extra: [[UInt8]] = []) -> [UInt8] {
        var rows: [UInt8] = []
        for y in 0..<height {
            rows.append(0)
            for x in 0..<width {
                rows.append(UInt8((x * 29 + y * 17 + 40) & 0xFF))
                rows.append(UInt8((x * 11 + y * 31 + 90) & 0xFF))
                rows.append(UInt8((x * 7 + y * 13 + 140) & 0xFF))
            }
        }
        var out: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        out += pngChunk("IHDR", be32(width) + be32(height) + [8, 2, 0, 0, 0])
        out += pngChunk("IDAT", zlib(rows))
        for chunk in extra { out += chunk }
        out += pngChunk("IEND", [])
        return out
    }

    static func pngText(_ key: String, _ text: String) -> [UInt8] {
        pngChunk("tEXt", Array(key.utf8) + [0] + Array(text.utf8))
    }

    static func pngZTXt(_ key: String, _ text: String) -> [UInt8] {
        pngChunk("zTXt", Array(key.utf8) + [0, 0] + zlib(Array(text.utf8)))
    }

    /// A zip with a central directory. Members are deflated unless `stored`.
    static func zip(_ members: [(name: String, data: [UInt8])], stored: Bool = false, encrypted: Bool = false) -> [UInt8] {
        var out: [UInt8] = []
        var central: [UInt8] = []
        for (name, data) in members {
            let body = stored ? data : deflate(data)
            let head =
                le16(20) + le16(encrypted ? 1 : 0) + le16(stored ? 0 : 8) + le16(0) + le16(0x21)
                + le32(Int(CRC32.checksum(data))) + le32(body.count) + le32(data.count) + le16(name.utf8.count) + le16(0)
            let offset = out.count
            out += [0x50, 0x4B, 0x03, 0x04] + head + Array(name.utf8) + body
            let tail: [UInt8] = le16(0) + le16(0) + le16(0) + le32(0) + le32(offset)
            central += [0x50, 0x4B, 0x01, 0x02] as [UInt8]
            central += le16(20)
            central += head
            central += tail
            central += Array(name.utf8)
        }
        let start = out.count
        out += central
        out += [0x50, 0x4B, 0x05, 0x06] + le16(0) + le16(0) + le16(members.count) + le16(members.count)
        out += le32(central.count) + le32(start) + le16(0)
        return out
    }

    static func cleanJPEG() throws -> [UInt8] {
        try Repo.bytes(dir + "clean-jfif.jpg")
    }

    /// The JPEG with a COM segment after the JFIF header.
    static func jpegWithComment(_ jpeg: [UInt8], _ text: String) -> [UInt8] {
        let app0End = 4 + jpeg.u16be(4)
        return jpeg.slice(0, app0End) + [0xFF, 0xFE] + [UInt8((text.utf8.count + 2) >> 8), UInt8((text.utf8.count + 2) & 0xFF)]
            + Array(text.utf8) + jpeg.slice(app0End)
    }

    static func skipped(_ result: HuntResult) -> [String] {
        guard case .array(let rows)? = result.budget["skipped"] else { return [] }
        return rows.compactMap { row -> String? in
            guard case .object(let o) = row, case .string(let what)? = o["what"], case .string(let why)? = o["why"]
            else { return nil }
            return "\(what): \(why)"
        }
    }

    static func methods(_ result: HuntResult) -> [String] {
        result.findings.map { "\($0.family)/\($0.method)" }
    }

    static func hunt(_ data: [UInt8], limits: HuntLimits = HuntLimits(), path: String? = nil) -> HuntResult {
        Hunt.run(
            data: data, path: path, budget: HuntBudget(limits: limits), cre: .default, flagPattern: nil,
            stopOnFlag: false, deep: false, wordlist: nil, control: .none)
    }
}

/// Collects progress reports from a run.
final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [String] = []

    func add(_ stage: String) {
        lock.lock()
        rows.append(stage)
        lock.unlock()
    }

    var stages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return rows
    }
}

final class HuntCoreTests: XCTestCase {
    // MARK: - Recorded vectors

    func vectors(_ name: String) throws -> [JSONObject] {
        guard case .object(let doc) = try Repo.json(HuntFixtures.dir + "unit_vectors.json"),
            case .array(let rows)? = doc[name]
        else {
            XCTFail("fixture shape")
            return []
        }
        return rows.compactMap { row -> JSONObject? in
            if case .object(let o) = row { return o }
            return nil
        }
    }

    func input(_ row: JSONObject) -> [UInt8] {
        guard case .string(let text)? = row["in"] else { return [] }
        return HuntFixtures.unhex(text)
    }

    func testStringsMatchRecordedVectors() throws {
        let rows = try vectors("strings")
        XCTAssertGreaterThan(rows.count, 20)
        for row in rows {
            XCTAssertEqual(JSONValue(HuntStrings.extractStrings(input(row))), row["out"])
        }
    }

    func testTextSniffMatchesRecordedVectors() throws {
        let rows = try vectors("text")
        XCTAssertGreaterThan(rows.count, 100)
        for row in rows {
            XCTAssertEqual(JSONValue.bool(CaseHunt.looksLikeText(input(row))), row["out"], "\(row["in"] ?? .null)")
        }
    }

    func testPayloadInspectionMatchesRecordedVectors() throws {
        let rows = try vectors("payload")
        XCTAssertGreaterThan(rows.count, 50)
        for row in rows {
            let hits = HuntBudget.use(HuntBudget()) {
                HuntPayloads.inspectPayload(input(row), .default).map { hit -> JSONValue in
                    var o = JSONObject()
                    o["kind"] = .string(hit.kind)
                    o["flags"] = JSONValue(hit.flags)
                    o["text"] = .string(hit.text)
                    o["confidence"] = .double(hit.confidence)
                    o["name"] = JSONValue(hit.name)
                    o["offset"] = JSONValue(hit.offset)
                    return .object(o)
                }
            }
            XCTAssertEqual(JSONValue.array(hits), row["out"], "\(row["in"] ?? .null)")
        }
    }

    func testStringsRunsAndLimit() {
        let data = Array("short\u{0}long enough run\u{1}another printable run".utf8)
        XCTAssertEqual(HuntStrings.extractStrings(data), ["long enough run", "another printable run"])
        var many: [UInt8] = []
        for i in 0..<600 { many += Array("run-number-\(i)".utf8) + [0] }
        XCTAssertEqual(HuntStrings.extractStrings(many).count, 400)
        XCTAssertEqual(HuntStrings.extractStrings(many, limit: 5).count, 5)
    }

    // MARK: - Result shape

    func testSchema3KeysAndFlagInPNGText() {
        let data = HuntFixtures.png(extra: [HuntFixtures.pngText("Comment", "FLAG{schema-three}")])
        let result = HuntFixtures.hunt(data)
        XCTAssertEqual(result.kind, "png")
        XCTAssertEqual(result.flags, ["FLAG{schema-three}"])
        XCTAssertEqual(result.status(), "flags")
        XCTAssertEqual(result.summary(), "1 flag  FLAG{schema-three}")
        guard case .object(let doc) = result.toJSON() else { return XCTFail("shape") }
        XCTAssertEqual(
            doc.keys,
            [
                "schema_version", "path", "sha256", "kind", "size", "elapsed_ms", "status", "summary", "complete",
                "flag_count", "finding_count", "hit_count", "info_count", "flags", "notes", "artifacts", "budget",
                "findings",
            ])
        XCTAssertEqual(doc["schema_version"], .int(3))
        XCTAssertEqual(doc["sha256"], .string(SHA256.hex(data)))
        XCTAssertEqual(doc["artifacts"], .array([]))
        XCTAssertEqual(result.findings.count, result.hits().count + result.infos().count)
        let text = result.findings.first { $0.method == "png-tEXt:Comment" }
        XCTAssertEqual(text?.family, "container")
        XCTAssertEqual(text?.text, "FLAG{schema-three}")
        XCTAssertEqual(text?.flagHit, true)
        XCTAssertEqual(text?.tier, "hit")
        XCTAssertEqual(text?.chain, ["container/png-tEXt:Comment"])
        XCTAssertEqual(text?.depth, 0)
        XCTAssertEqual(text?.confidence, 0.95)
        XCTAssertEqual(text?.evidence, "Comment")
        XCTAssertEqual(text?.length, 18)
    }

    func testFindingIdsParentsAndChain() {
        let flag = "FLAG{three-deep}"
        let inner = HuntFixtures.png(extra: [HuntFixtures.pngZTXt("Comment", flag)])
        let middle = HuntFixtures.zip([("layer.png", inner)])
        let outer = HuntFixtures.zip([("inner.zip", middle), ("readme.txt", Array("nothing here\n".utf8))])
        XCTAssertEqual(outer.find(Array(flag.utf8)), -1)
        let result = HuntFixtures.hunt(outer)
        XCTAssertEqual(result.flags, [flag])
        let ids = result.findings.map { $0.id }
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertFalse(ids.contains(""))
        for finding in result.findings {
            if let parent = finding.parent { XCTAssertTrue(ids.contains(parent)) }
            XCTAssertFalse(finding.chain.isEmpty)
        }
        let flagged = result.findings.filter { $0.flagHit }
        XCTAssertEqual(flagged.first?.depth, 2)
        XCTAssertEqual(flagged.first?.chain, ["zip:inner.zip", "zip:layer.png", "container/png-zTXt:Comment"])
        XCTAssertEqual(flagged.first?.tier, "hit")
        XCTAssertTrue(result.complete)
    }

    func testCleanJFIFJPEGIsEmpty() throws {
        let result = HuntFixtures.hunt(try HuntFixtures.cleanJPEG())
        XCTAssertEqual(result.kind, "jpeg")
        XCTAssertEqual(result.status(), "empty")
        XCTAssertEqual(result.flags, [])
        XCTAssertTrue(result.hits().isEmpty, "\(HuntFixtures.methods(result))")
        let infos = result.infos()
        XCTAssertTrue(infos.contains { $0.method == "jpeg-APP0" })
        XCTAssertEqual(result.summary(), "no flags  no extract hits")
        guard case .object(let doc) = result.toJSON() else { return XCTFail("shape") }
        XCTAssertEqual(doc["hit_count"], .int(0))
        XCTAssertEqual(doc["info_count"], .int(infos.count))
        XCTAssertEqual(doc["finding_count"], .int(infos.count))
        XCTAssertTrue(result.complete)
        XCTAssertTrue(result.notes.contains("F5/nsF5 payload extract is not implemented."))
        XCTAssertTrue(result.notes.contains("No container text, trailing payload, LSB bitstream, or FLAG{} found."))
    }

    func testJPEGCommentIsStillAHit() throws {
        let data = HuntFixtures.jpegWithComment(try HuntFixtures.cleanJPEG(), "a note that is not a flag")
        let result = HuntFixtures.hunt(data)
        XCTAssertEqual(result.status(), "findings")
        XCTAssertTrue(result.hits().contains { $0.method == "jpeg-COM" && $0.text == "a note that is not a flag" })
        XCTAssertEqual(result.summary(), "\(result.hits().count) findings  no FLAG{}")
    }

    func testCleanPNGIsEmptyAndComplete() {
        let result = HuntFixtures.hunt(HuntFixtures.png(width: 16, height: 16))
        XCTAssertEqual(result.status(), "empty")
        XCTAssertTrue(result.hits().isEmpty, "\(HuntFixtures.methods(result))")
        XCTAssertTrue(result.complete)
        XCTAssertEqual(HuntFixtures.skipped(result), [])
    }

    func testFinalNotesFollowTheKind() {
        let gz = HuntFixtures.hunt(HuntFixtures.gzip(Array("plain notes, nothing hidden\n".utf8)))
        XCTAssertEqual(gz.kind, "gzip")
        XCTAssertEqual(gz.status(), "empty")
        XCTAssertTrue(gz.notes.contains("No flag or nested payload in the archive members."))
        let raw = HuntFixtures.hunt([1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(raw.kind, "unknown")
        XCTAssertEqual(
            raw.notes,
            [
                "pixel load failed: cannot identify image file",
                "No container text, trailing payload, LSB bitstream, or FLAG{} found.",
                "Encrypted stego and keyed JPEG tools need a later hunt phase or --wordlist adapter.",
            ])
    }

    // MARK: - Transforms in a carrier

    func testHuntReadsEncodedTextInACarrier() {
        let flag = "FLAG{carried-base64}"
        let encoded = Data(flag.utf8).base64EncodedString()
        let data = HuntFixtures.png(extra: [HuntFixtures.pngText("Comment", encoded)])
        XCTAssertEqual(data.find(Array(flag.utf8)), -1)
        let result = HuntFixtures.hunt(data)
        XCTAssertEqual(result.flags, [flag])
        let decoded = result.findings.filter { $0.family == "transform" }
        XCTAssertEqual(decoded.first?.flagHit, true)
        XCTAssertNotNil(decoded.first?.parent)
        XCTAssertEqual(decoded.first?.chain.count, 2)
        XCTAssertEqual(decoded.first?.method, "base64")
    }

    func testEncodedStringRunHasNoParent() {
        let flag = "FLAG{carried-base64-twice}"
        let twice = Data(Data(flag.utf8).base64EncodedString().utf8).base64EncodedString()
        let result = HuntFixtures.hunt(Array("note\n\(twice)\n".utf8))
        XCTAssertEqual(result.flags, [flag])
        let decoded = result.findings.filter { $0.family == "transform" }
        XCTAssertEqual(decoded.first?.flagHit, true)
        XCTAssertNil(decoded.first?.parent)
        XCTAssertEqual(decoded.first?.extra["origin"], .string("strings/ascii-run"))
    }

    func testXorTrailingPayloadInAPNG() {
        let flag = "FLAG{xor-trailing}"
        let tail = Array("hidden note: \(flag) end of note".utf8).map { $0 ^ 0x5A }
        let data = HuntFixtures.png() + tail
        XCTAssertEqual(data.find(Array(flag.utf8)), -1)
        let result = HuntFixtures.hunt(data)
        XCTAssertEqual(result.flags, [flag])
        XCTAssertTrue(HuntFixtures.methods(result).contains("transform/xor:0x5a"))
        XCTAssertTrue(HuntFixtures.methods(result).contains("carve/trailing"))
    }

    func testCustomFlagPattern() throws {
        let data = HuntFixtures.png(extra: [HuntFixtures.pngText("Comment", "EVENT{custom-prefix}")])
        XCTAssertEqual(try Hunt.run(data: data, path: nil).flags, [])
        let custom = try Hunt.run(data: data, path: nil, options: HuntOptions(flagPattern: #"EVENT\{[^}]+\}"#))
        XCTAssertEqual(custom.flags, ["EVENT{custom-prefix}"])
        XCTAssertThrowsError(try Hunt.run(data: data, path: nil, options: HuntOptions(flagPattern: "(")))
    }

    // MARK: - Archives

    func testExpandReadsZipAndGzip() {
        let budget = HuntBudget()
        let zip = HuntFixtures.zip([("a.txt", Array("alpha".utf8)), ("dir/b.txt", Array("beta".utf8))])
        let members = HuntArchives.expand(zip, kind: "zip", budget: budget)
        XCTAssertEqual(members.map { $0.name }, ["a.txt", "dir/b.txt"])
        XCTAssertEqual(members.map { $0.data }, [Array("alpha".utf8), Array("beta".utf8)])
        XCTAssertEqual(members.map { $0.note }, [nil, nil])
        XCTAssertEqual(
            HuntArchives.expand(HuntFixtures.gzip(Array("gamma".utf8)), kind: "gzip", budget: budget).map { $0.data },
            [Array("gamma".utf8)])
        XCTAssertTrue(HuntArchives.expand(Array("not an archive at all".utf8), kind: "zip", budget: budget).isEmpty)
        XCTAssertTrue(
            HuntArchives.expand([0x1F, 0x8B, 0x08, 0x00] + Array("garbage".utf8), kind: "gzip", budget: budget).isEmpty)
        XCTAssertEqual(budget.inflated, 14)
    }

    func testZipWithoutCentralDirectoryIsReadFromLocalHeaders() {
        let whole = HuntFixtures.zip([("a.txt", Array("alpha".utf8))])
        let cut = whole.slice(0, whole.find([0x50, 0x4B, 0x01, 0x02]))
        let members = HuntArchives.expand(cut, kind: "zip", budget: HuntBudget())
        XCTAssertEqual(members.map { $0.name }, ["a.txt"])
        XCTAssertEqual(members.first?.note, "read from the local header; the zip has no usable central directory")
    }

    func testCleanZipWithStoredMembersHasNoHits() {
        let zip = HuntFixtures.zip(
            [
                ("photo.png", HuntFixtures.png(width: 16, height: 16)),
                ("notes.gz", HuntFixtures.gzip(Array(String(repeating: "plain notes, nothing hidden\n", count: 20).utf8))),
                ("readme.txt", Array("an ordinary archive\n".utf8)),
            ], stored: true)
        let result = HuntFixtures.hunt(zip)
        XCTAssertEqual(result.status(), "empty", "\(result.hits().map { "\($0.family)/\($0.method)" })")
        XCTAssertTrue(HuntFixtures.methods(result).contains("carve/zip-member"))
    }

    func testMemberOfATrailingZipIsReportedOnce() {
        let flag = "FLAG{trailing-zip-member}"
        let inner = HuntFixtures.png(extra: [HuntFixtures.pngZTXt("Comment", flag)])
        let data = HuntFixtures.png(width: 16, height: 16) + HuntFixtures.zip([("inner.png", inner)], stored: true)
        let result = HuntFixtures.hunt(data)
        XCTAssertEqual(result.flags, [flag])
        XCTAssertFalse(HuntFixtures.methods(result).contains("carve/png"))
        XCTAssertEqual(result.findings.filter { $0.flagHit }.count, 1)
    }

    func testZipAfterAGzipStreamIsStillRead() {
        let flag = "FLAG{zip-after-gzip}"
        let zip = HuntFixtures.zip([("f.txt", Array(String(repeating: flag + " ", count: 8).utf8))])
        let first = HuntFixtures.gzip(Array(String(repeating: "plain text in the first stream\n", count: 10).utf8))
        let data = first + zip
        XCTAssertEqual(data.find(Array(flag.utf8)), -1)
        XCTAssertTrue(HuntFixtures.hunt(data).flags.contains(flag))
    }

    func testEncryptedZipMemberIsNamedNotGuessed() {
        let secret: [UInt8] = [0x8F, 0x11, 0x92, 0x07, 0x55, 0xAA, 0x31, 0x0C, 0x77, 0x10, 0x22, 0x3B, 0x9A]
        let zip = HuntFixtures.zip([("secret.txt", secret)], stored: true, encrypted: true)
        let result = HuntFixtures.hunt(zip)
        XCTAssertEqual(result.flags, [])
        XCTAssertTrue(
            result.notes.contains("encrypted zip member secret.txt: pass --wordlist to try passwords"), "\(result.notes)")
    }

    func testSameChildIsHuntedOnce() {
        let flag = "FLAG{one-child}"
        let inner = HuntFixtures.png(extra: [HuntFixtures.pngZTXt("Comment", flag)])
        let zip = HuntFixtures.zip((0..<6).map { ("copy\($0).png", inner) })
        let result = HuntFixtures.hunt(zip)
        XCTAssertEqual(result.flags, [flag])
        XCTAssertEqual(result.findings.filter { $0.flagHit }.count, 1)
        guard case .object(let spent)? = result.budget["spent"] else { return XCTFail("shape") }
        XCTAssertEqual(spent["children"], .int(1))
    }

    func testWordlistLines() {
        let text = " alpha \nbeta\r\n\nalpha\n\u{2028}gamma"
        XCTAssertEqual(
            HuntArchives.passwords(fromWordlist: text).map { String(decoding: $0, as: UTF8.self) },
            ["alpha", "beta", "gamma"])
        let many = (0..<100).map { "pw\($0)" }.joined(separator: "\n")
        XCTAssertEqual(HuntArchives.passwords(fromWordlist: many).count, 64)
    }

    // MARK: - Budget

    func testInflateCapIsANamedSkipAndTheHuntGoesOn() {
        var limits = HuntLimits()
        limits.maxInflateBytes = 4096
        let bomb = HuntFixtures.pngChunk("zTXt", Array("Comment".utf8) + [0, 0] + HuntFixtures.zlib([UInt8](repeating: 0, count: 10_000)))
        let data = HuntFixtures.png(extra: [bomb, HuntFixtures.pngText("Comment", "FLAG{after-the-bomb}")])
        let result = HuntFixtures.hunt(data, limits: limits)
        XCTAssertFalse(result.complete)
        XCTAssertEqual(HuntFixtures.skipped(result), ["PNG zTXt chunk: inflate cap 4096 bytes per stream"])
        XCTAssertTrue(result.notes.contains("budget: PNG zTXt chunk skipped (inflate cap 4096 bytes per stream)"))
        XCTAssertEqual(result.flags, ["FLAG{after-the-bomb}"])
        guard case .object(let doc) = result.toJSON() else { return XCTFail("shape") }
        XCTAssertEqual(doc["complete"], .bool(false))
    }

    func testGzipBombIsCapped() {
        var limits = HuntLimits()
        limits.maxInflateBytes = 4096
        let result = HuntFixtures.hunt(HuntFixtures.gzip([UInt8](repeating: 0, count: 20_000)), limits: limits)
        XCTAssertFalse(result.complete)
        XCTAssertTrue(HuntFixtures.skipped(result).contains("gzip stream: inflate cap 4096 bytes per stream"))
    }

    func testZipMemberCountAndSizeCaps() {
        let many = HuntFixtures.zip((0..<40).map { ("f\($0).txt", Array("line \($0)\n".utf8)) })
        var limits = HuntLimits()
        limits.maxMembers = 25
        let capped = HuntFixtures.hunt(many, limits: limits)
        XCTAssertFalse(capped.complete)
        XCTAssertTrue(HuntFixtures.skipped(capped).contains("zip members: member cap 25 of 40"))

        limits = HuntLimits()
        limits.maxInflateBytes = 4096
        let zip = HuntFixtures.zip(
            [("big.bin", [UInt8](repeating: 0, count: 9000)), ("note.txt", Array("FLAG{small-member-still-read}".utf8))])
        let result = HuntFixtures.hunt(zip, limits: limits)
        XCTAssertFalse(result.complete)
        XCTAssertTrue(HuntFixtures.skipped(result).contains("zip member big.bin: inflate cap 4096 bytes per stream"))
        XCTAssertTrue(result.flags.contains("FLAG{small-member-still-read}"))
    }

    func testTotalInflateCapSpansStreams() {
        var limits = HuntLimits()
        limits.maxInflateBytes = 4096
        limits.maxTotalInflate = 10_000
        let zip = HuntFixtures.zip((0..<6).map { ("m\($0).bin", [UInt8](repeating: UInt8($0 + 1), count: 3000)) })
        let result = HuntFixtures.hunt(zip, limits: limits)
        XCTAssertFalse(result.complete)
        XCTAssertTrue(HuntFixtures.skipped(result).contains { $0.contains("total inflate cap 10000 bytes") })
        guard case .object(let spent)? = result.budget["spent"], case .int(let used)? = spent["inflate_bytes"] else {
            return XCTFail("shape")
        }
        XCTAssertLessThanOrEqual(used, 10_000)
    }

    func testNestedZipStopsAtDepthCap() {
        var blob = Array("FLAG{below-the-depth-cap}\n".utf8)
        for k in 0..<8 {
            blob = HuntFixtures.zip([(k == 0 ? "note.txt" : "level\(k).zip", blob)])
        }
        let result = HuntFixtures.hunt(blob)
        XCTAssertFalse(result.complete)
        XCTAssertTrue(HuntFixtures.skipped(result).contains { $0.contains("depth cap 3") }, "\(HuntFixtures.skipped(result))")
        XCTAssertEqual(result.flags, [])
        let deeper = HuntFixtures.hunt(blob, limits: .unlimited)
        XCTAssertEqual(deeper.flags, ["FLAG{below-the-depth-cap}"])
        guard case .object(let limits)? = deeper.budget["limits"] else { return XCTFail("shape") }
        XCTAssertEqual(limits["wall_ms"], .null)
        XCTAssertEqual(limits["max_depth"], .int(8))
    }

    func testInputReadCap() {
        var limits = HuntLimits()
        limits.maxInputBytes = 1024
        var data: [UInt8] = []
        for _ in 0..<4096 { data += [1, 2, 3, 4] }
        let result = HuntFixtures.hunt(data, limits: limits)
        XCTAssertEqual(result.size, 1024)
        XCTAssertEqual(result.sha256, SHA256.hex(data.slice(0, 1024)))
        XCTAssertFalse(result.complete)
        XCTAssertEqual(HuntFixtures.skipped(result), ["input tail: file is 16384 bytes, read cap 1024"])
    }

    func testBudgetOptions() throws {
        let data = HuntFixtures.png()
        XCTAssertThrowsError(try Hunt.run(data: data, path: nil, options: HuntOptions(wallMs: 0))) { error in
            XCTAssertEqual("\(error)", "--budget-ms must be positive")
        }
        XCTAssertThrowsError(try Hunt.run(data: data, path: nil, options: HuntOptions(maxPixels: -1))) { error in
            XCTAssertEqual("\(error)", "--max-pixels must be positive")
        }
        XCTAssertThrowsError(try Hunt.run(data: data, path: nil, options: HuntOptions(wallMs: 5, noBudget: true))) { error in
            XCTAssertEqual("\(error)", "--no-budget cannot be combined with --budget-ms or --max-pixels")
        }
        let lifted = try Hunt.run(data: data, path: nil, options: HuntOptions(noBudget: true))
        guard case .object(let limits)? = lifted.budget["limits"] else { return XCTFail("shape") }
        XCTAssertEqual(limits["wall_ms"], .null)
        XCTAssertEqual(limits["max_pixels"], .null)
        let tuned = try Hunt.run(data: data, path: nil, options: HuntOptions(wallMs: 30_000, maxPixels: 1_000_000))
        guard case .object(let set)? = tuned.budget["limits"] else { return XCTFail("shape") }
        XCTAssertEqual(set["wall_ms"], .int(30_000))
        XCTAssertEqual(set["max_pixels"], .int(1_000_000))
        XCTAssertEqual(set["max_input_bytes"], .int(268_435_456))
    }

    // MARK: - Run control

    func testStopOnFlagEndsTheHuntEarly() throws {
        let data = HuntFixtures.png(extra: [HuntFixtures.pngText("Comment", "FLAG{first}")]) + Array("FLAG{second}".utf8)
        let all = try Hunt.run(data: data, path: nil)
        XCTAssertEqual(all.flags, ["FLAG{first}", "FLAG{second}"])
        let first = try Hunt.run(data: data, path: nil, options: HuntOptions(stopOnFlag: true))
        XCTAssertEqual(first.flags, ["FLAG{first}"])
        XCTAssertTrue(first.complete)
    }

    func testCancelledRunIsANamedSkip() throws {
        let control = RunControl(isCancelled: { true })
        let data = HuntFixtures.png(extra: [HuntFixtures.pngText("Comment", "FLAG{never-read}")])
        let result = try Hunt.run(data: data, path: nil, options: HuntOptions(control: control))
        XCTAssertFalse(result.complete)
        XCTAssertEqual(HuntFixtures.skipped(result), ["remaining passes: run cancelled"])
        XCTAssertEqual(result.flags, [])
        XCTAssertEqual(result.notes, ["budget: remaining passes skipped (run cancelled)"])
    }

    func testEachPassReportsItsName() throws {
        let log = ProgressLog()
        let control = RunControl(progress: { stage, _ in log.add(stage) })
        _ = try Hunt.run(data: HuntFixtures.png(), path: nil, options: HuntOptions(control: control))
        let stages = log.stages
        for name in ["chunks", "carve", "strings", "raw-flags"] {
            XCTAssertTrue(stages.contains(name), name)
        }
        XCTAssertEqual(stages.filter { $0 == "chunks" }.count, 1)
        let order = ["chunks", "carve", "strings", "raw-flags"].compactMap { stages.firstIndex(of: $0) }
        XCTAssertEqual(order, order.sorted())
    }

    func testPassRegistryOrder() {
        let names = HuntPasses.passes(for: "jpeg").map { $0.name }
        for name in ["jpeg-notes", "chunks", "carve", "strings", "raw-flags", "jsteg", "adapters"] {
            XCTAssertTrue(names.contains(name), name)
        }
        XCTAssertEqual(names.first, "jpeg-notes")
        let orders = HuntPasses.passes(for: "jpeg").map { $0.order }
        XCTAssertEqual(orders, orders.sorted())
        XCTAssertFalse(HuntPasses.passes(for: "png").contains { $0.name == "jsteg" })
        XCTAssertTrue(HuntPasses.passes(for: "tar").contains { $0.name == "tar" })
    }

    func testAdaptersNoteWhenNoTools() throws {
        let data = HuntFixtures.jpegWithComment(try HuntFixtures.cleanJPEG(), "hello")
        let named = try Hunt.run(data: data, path: "plain.jpg", options: HuntOptions(wordlist: [Array("veilscan-gym".utf8)]))
        XCTAssertEqual(named.path, "plain.jpg")
        XCTAssertTrue(named.notes.contains("No PATH stego adapters (stegseek, steghide, outguess, jpseek)."))
        XCTAssertTrue(named.notes.contains("wordlist unused (no adapter binary)"))
        let unnamed = try Hunt.run(data: data, path: nil, options: HuntOptions(wordlist: []))
        XCTAssertTrue(unnamed.notes.contains("wordlist unused (need a filesystem JPEG path for adapters)"))
        let plain = try Hunt.run(data: data, path: nil)
        XCTAssertFalse(plain.notes.contains { $0.contains("adapter") && $0.contains("wordlist unused") })
    }
}
