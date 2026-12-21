import XCTest

@testable import VeilScanCore

/// The PDF pass against output recorded from `pdf_pass` and `pdf_stream_spans`.
final class HuntPDFTests: XCTestCase {
    static let fixtures = "ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/pdf/"

    /// The reference output was recorded with `pdf_pass` called this many frames deep.
    static let recordedDepth = 4

    private func fixture(_ name: String) throws -> [UInt8] {
        try Repo.bytes(Self.fixtures + name)
    }

    private func run(_ name: String, stopOnFlag: Bool = false) throws -> PDFPassResult {
        let flags = try FlagPattern.compile(nil)
        let data = try fixture(name)
        return HuntBudget.use(HuntBudget.load()) {
            PDFHunt.run(data, flags: flags, stopOnFlag: stopOnFlag, referenceDepth: Self.recordedDepth)
        }
    }

    private func methods(_ result: PDFPassResult) -> [String] {
        result.findings.map { $0.family + "/" + $0.method }
    }

    private func flags(_ result: PDFPassResult) -> [String] {
        var out: [String] = []
        for finding in result.findings {
            guard case .array(let items)? = finding.extra["flags"] else { continue }
            for item in items {
                if let flag = item.stringValue, !out.contains(flag) { out.append(flag) }
            }
        }
        return out
    }

    /// The same document the reference driver writes. A PNG child made from an image
    /// stream is compared by its pixels, because its compressed bytes are this encoder's.
    private func report(_ data: [UInt8], flags: FlagPattern, stopOnFlag: Bool, depth: Int) throws -> JSONValue {
        let budget = HuntBudget.load()
        let result = HuntBudget.use(budget) {
            PDFHunt.run(data, flags: flags, stopOnFlag: stopOnFlag, referenceDepth: depth)
        }
        var o = JSONObject()
        o["findings"] = .array(result.findings.map { $0.toJSON() })
        o["notes"] = JSONValue(result.notes)
        o["artifacts"] = JSONValue(result.artifacts)
        var children: [JSONValue] = []
        for (label, blob) in result.recurse {
            var row = JSONObject()
            row["label"] = .string(label)
            if label.hasPrefix("pdf:image:") && PNG.isPNG(blob) {
                let image = try PNG.decode(blob)
                var png = JSONObject()
                png["mode"] = .string(image.mode)
                png["width"] = .int(image.width)
                png["height"] = .int(image.height)
                png["pixels_sha256"] = .string(SHA256.hex(image.pixels))
                row["png"] = .object(png)
            } else {
                row["length"] = .int(blob.count)
                row["sha256"] = .string(SHA256.hex(blob))
            }
            children.append(.object(row))
        }
        o["recurse"] = .array(children)
        var used = JSONObject()
        used["inflated"] = .int(budget.inflated)
        used["skipped"] = .array(
            budget.skipped.map { row in
                var s = JSONObject()
                s["what"] = .string(row.what)
                s["why"] = .string(row.why)
                return .object(s)
            })
        o["budget"] = .object(used)
        o["spans"] = .array(
            PDFHunt.streamSpans(data, referenceDepth: depth).map { .array([.int($0.0), .int($0.1)]) })
        // Through text, so a whole-number confidence compares the way the recorded one parses.
        return try JSONValue.parse(JSONValue.object(o).serialized(indent: nil))
    }

    /// Findings, notes, children, budget use, and stream spans of every fixture, as whole
    /// documents: plain, with stop-on-flag, and at the call depth of `python -m veilscan hunt`.
    func testFixturesMatchReference() throws {
        guard case .object(let expected) = try Repo.json(Self.fixtures + "expected.json") else {
            return XCTFail("expected.json")
        }
        XCTAssertEqual(expected.count, 161)
        let flags = try FlagPattern.compile(nil)
        var stopRows = 0
        var deepRows = 0
        for (name, row) in expected.pairs {
            guard case .object(let variants) = row, let plain = variants["depth4"] else {
                XCTFail("no reference for \(name)")
                continue
            }
            let data = try fixture(name)
            XCTAssertEqual(
                try report(data, flags: flags, stopOnFlag: false, depth: Self.recordedDepth), plain, name)
            // A variant is recorded only where it differs from the plain run.
            if variants["depth4_stop"] != nil { stopRows += 1 }
            XCTAssertEqual(
                try report(data, flags: flags, stopOnFlag: true, depth: Self.recordedDepth),
                variants["depth4_stop"] ?? plain, name + " stop-on-flag")
            if variants["depth17"] != nil { deepRows += 1 }
            XCTAssertEqual(
                try report(data, flags: flags, stopOnFlag: false, depth: PDFHunt.defaultReferenceDepth),
                variants["depth17"] ?? plain, name + " depth 17")
        }
        XCTAssertEqual(stopRows, 15)
        XCTAssertEqual(deepRows, 5)
    }

    func testChannelsSurviveCompression() throws {
        let hidden = [
            ("gym-js.pdf", "FLAG{pdf-js}", "pdf/javascript"),
            ("gym-embed.pdf", "FLAG{pdf-embed}", "pdf/embedded-file"),
            ("gym-invisible.pdf", "FLAG{pdf-invisible}", "pdf/invisible-text"),
            ("gym-white-fill.pdf", "FLAG{pdf-white-fill}", "pdf/white-text"),
        ]
        for (name, flag, method) in hidden {
            XCTAssertEqual(try fixture(name).find(Array("FLAG{".utf8)), -1, name)
            let result = try run(name)
            XCTAssertEqual(flags(result), [flag], name)
            XCTAssertTrue(methods(result).contains(method), name)
        }

        let info = try run("gym-info.pdf")
        XCTAssertEqual(flags(info), ["FLAG{pdf-info}"])
        XCTAssertEqual(methods(info), ["pdf/structure", "pdf/info"])

        XCTAssertEqual(flags(try run("gym-trail.pdf")), ["FLAG{pdf-trail}"])

        let comment = try run("gym-comment.pdf")
        XCTAssertEqual(flags(comment), ["FLAG{pdf-comment}"])
        XCTAssertTrue(methods(comment).contains("pdf/comment"))

        let old = try run("gym-incremental.pdf")
        XCTAssertEqual(flags(old), ["FLAG{pdf-old}"])
        XCTAssertTrue(methods(old).contains("pdf/superseded"))
    }

    /// The flag sits in a text chunk of a PNG that the PDF embeds compressed. The pass hands
    /// the exact PNG to the pipeline as a child.
    func testNestedPNGIsHandedOn() throws {
        let data = try fixture("gym-nested-png.pdf")
        XCTAssertEqual(data.find(Array("FLAG{pdf-nested-png}".utf8)), -1)
        let result = try run("gym-nested-png.pdf")
        XCTAssertEqual(flags(result), [])
        XCTAssertEqual(result.recurse.count, 1)
        XCTAssertEqual(result.recurse.first?.0, "pdf:embed:hidden.png")
        let child = result.recurse.first?.1 ?? []
        XCTAssertEqual(child.count, 4789)
        XCTAssertEqual(SHA256.hex(child), "c17b400adcc492f5489d0401502156754bf6f83cb9eb82836b4b1ab668d3e66f")
        XCTAssertTrue(PNG.isPNG(child))
        let texts = PNG.chunks(child).filter { $0.type == "zTXt" }
        XCTAssertEqual(texts.count, 1)
    }

    func testCleanPDFHasNoFlag() throws {
        for name in ["clean-00.pdf", "clean-01.pdf", "clean-02.pdf", "clean-03.pdf", "pillow-rgb.pdf", "matplotlib.pdf"] {
            let result = try run(name)
            XCTAssertEqual(flags(result), [], name)
            XCTAssertEqual(methods(result).first, "pdf/structure", name)
            XCTAssertFalse(result.findings.contains { $0.flagHit }, name)
        }
    }

    /// The engine writes no files, so no finding names an artifact.
    func testNoArtifacts() throws {
        for name in ["gym-embed.pdf", "gym-nested-png.pdf", "pillow-rgb.pdf", "edge-img-dct.pdf", "edge-emb-pdf.pdf"] {
            let result = try run(name)
            XCTAssertEqual(result.artifacts, [], name)
            XCTAssertFalse(result.findings.contains { $0.artifactName != nil }, name)
        }
    }

    func testObjectStreamFlagsAreNotPlaintext() throws {
        let plants = [
            ("gym-objstm-info.pdf", "FLAG{pdf-objstm-info}", "pdf/info"),
            ("gym-objstm-js.pdf", "FLAG{pdf-objstm-js}", "pdf/javascript"),
            ("gym-objstm-embed.pdf", "FLAG{pdf-objstm-embed}", "pdf/embedded-file"),
        ]
        for (name, flag, method) in plants {
            let data = try fixture(name)
            XCTAssertEqual(data.find(Array("FLAG{".utf8)), -1, name)
            XCTAssertEqual(data.find(Array("trailer".utf8)), -1, name)
            let result = try run(name)
            XCTAssertEqual(flags(result), [flag], name)
            XCTAssertTrue(methods(result).contains(method), name)
            XCTAssertTrue(
                result.findings.contains { $0.evidence.contains("objstm=1") && $0.evidence.contains("xrefstream=1") },
                name)
            XCTAssertFalse(result.notes.contains { $0.contains("index skipped") }, name)
        }
    }

    func testFreedInfoIsNotTheCurrentHit() throws {
        let live = "FLAG{pdf-xref-free}"
        let old = "FLAG{pdf-xref-old}"
        let data = try fixture("gym-xref-free.pdf")
        XCTAssertEqual(data.find(Array(live.utf8)), -1)
        XCTAssertGreaterThanOrEqual(data.find(Array(old.utf8)), 0)
        let result = try run("gym-xref-free.pdf")
        XCTAssertTrue(flags(result).contains(live))
        let infoText = result.findings.filter { $0.method == "info" }.map { $0.text ?? "" }.joined(separator: "\n")
        XCTAssertTrue(infoText.contains(live))
        XCTAssertFalse(infoText.contains(old))
        XCTAssertFalse(result.notes.contains { $0.contains("index skipped") })
    }

    private func texts(_ result: PDFPassResult, _ method: String) -> [String] {
        result.findings.filter { $0.method == method }.map { $0.text ?? "" }
    }

    /// A stream is read to its `endstream` keyword when /Length is too long, missing, or an
    /// indirect reference, and to /Length when that is shorter.
    func testStreamWithWrongLength() throws {
        for name in ["long", "none", "ref", "ref-instream", "noend", "crlf"] {
            let result = try run("edge-slen-\(name).pdf")
            XCTAssertEqual(texts(result, "invisible-text"), ["FLAG{stream-len}"], name)
        }
        let short = try run("edge-slen-short.pdf")
        XCTAssertEqual(texts(short, "invisible-text"), [])
        let spans = PDFHunt.streamSpans(try fixture("edge-slen-short.pdf"))
        XCTAssertEqual(spans.map { [$0.0, $0.1] }, [[217, 222], [440, 459]])
    }

    func testObjectStreams() throws {
        for name in ["basic", "plain", "pred-00"] {
            XCTAssertEqual(texts(try run("edge-os-\(name).pdf"), "info"), ["in objstm FLAG{os-info}"], name)
        }
        // A wrong /N, a damaged header, and an unknown row filter leave the members unread.
        for name in ["n-01", "hdr-03", "pred-07"] {
            XCTAssertEqual(methods(try run("edge-os-\(name).pdf")), ["pdf/structure"], name)
        }
        let nested = try run("edge-os-nested.pdf")
        XCTAssertEqual(nested.notes, ["nested object stream 9 skipped"])

        // A later direct object replaces the member; the member is then the old revision.
        let replaced = try run("edge-os-supersede.pdf")
        XCTAssertEqual(texts(replaced, "info"), ["direct later"])
        XCTAssertEqual(texts(replaced, "superseded"), ["in objstm FLAG{os-info}"])

        let two = try run("edge-os-two.pdf")
        XCTAssertEqual(flags(two), ["FLAG{os-second}", "FLAG{os-info}"])
        XCTAssertTrue(two.findings[0].evidence.contains("objstm=2"))
    }

    func testXrefStreams() throws {
        // The last cross-reference section decides whether the Info object is in use.
        XCTAssertEqual(texts(try run("edge-xr-used.pdf"), "info"), ["five FLAG{xr-info}"])
        XCTAssertEqual(texts(try run("edge-xr-free.pdf"), "info"), [])
        XCTAssertEqual(texts(try run("edge-xr-two-last-used.pdf"), "info"), ["five FLAG{xr-info}"])
        XCTAssertEqual(texts(try run("edge-xr-pred08-f.pdf"), "info"), [])

        // An index that cannot be read is named, and nothing is treated as free.
        for name in ["edge-xr-dp09-f.pdf", "edge-xr-pred03-f.pdf"] {
            let result = try run(name)
            XCTAssertEqual(result.notes, ["xref stream index skipped"], name)
            XCTAssertEqual(texts(result, "info"), ["five FLAG{xr-info}"], name)
        }
        XCTAssertEqual(try run("edge-xr-last-bad.pdf").notes, ["xref stream index skipped"])
        XCTAssertTrue(try run("edge-xr-two-last-used.pdf").findings[0].evidence.contains("xrefstream=2"))
    }

    func testStopOnFlagEndsAtTheFirstFlag() throws {
        let full = try run("edge-os-two.pdf")
        let stopped = try run("edge-os-two.pdf", stopOnFlag: true)
        XCTAssertGreaterThan(flags(full).count, 1)
        XCTAssertLessThan(stopped.findings.count, full.findings.count)
        XCTAssertEqual(stopped.findings.last?.flagHit, true)
        XCTAssertEqual(stopped.findings.filter { $0.flagHit }.count, 1)
    }

    func testStreamSpans() throws {
        let data = try fixture("gym-objstm-js.pdf")
        let spans = PDFHunt.streamSpans(data)
        XCTAssertEqual(spans.map { [$0.0, $0.1] }, [[48, 64], [200, 386], [569, 613]])
        for (start, end) in spans {
            XCTAssertTrue(start <= end && end <= data.count)
        }
        XCTAssertEqual(PDFHunt.streamSpans([]).count, 0)
        XCTAssertEqual(PDFHunt.streamSpans(Array("not a pdf".utf8)).count, 0)
    }

    func testDamagedInputEndsWithNotes() throws {
        let flags = try FlagPattern.compile(nil)
        let whole = try fixture("gym-objstm-embed.pdf")
        // Every prefix and a byte flip at every position: no trap, and a result each time.
        for cut in 0...whole.count {
            let result = PDFHunt.run(Array(whole[0..<cut]), flags: flags)
            XCTAssertEqual(result.artifacts, [])
        }
        for at in 0..<whole.count {
            var damaged = whole
            damaged[at] ^= 0x5A
            _ = PDFHunt.run(damaged, flags: flags)
            _ = PDFHunt.streamSpans(damaged)
        }
        let empty = PDFHunt.run([], flags: flags)
        XCTAssertEqual(empty.notes, ["Not a PDF header."])
        XCTAssertEqual(empty.findings.count, 0)
    }
}
