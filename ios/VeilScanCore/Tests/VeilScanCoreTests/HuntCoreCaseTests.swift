import Foundation
import XCTest

@testable import VeilScanCore

/// Case run: files are chosen by content, every file gets a row, and nothing is dropped unseen.
final class HuntCoreCaseTests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("veilscan-case-\(UUID().uuidString)")
        root = base.appendingPathComponent("evidence")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("a"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("b"), withIntermediateDirectories: true)
        let jpeg = try HuntFixtures.cleanJPEG()
        func write(_ rel: String, _ data: [UInt8]) throws {
            try Data(data).write(to: root.appendingPathComponent(rel))
        }
        try write("holiday.txt", HuntFixtures.png(extra: [HuntFixtures.pngText("Comment", "FLAG{misnamed-png}")]))
        try write("blob", HuntFixtures.jpegWithComment(jpeg, "FLAG{no-extension}"))
        try write("a/photo.png", HuntFixtures.png(extra: [HuntFixtures.pngZTXt("Comment", "FLAG{same-stem-a}")]))
        try write("b/photo.png", HuntFixtures.png(extra: [HuntFixtures.pngZTXt("Comment", "FLAG{same-stem-b}")]))
        try write("copy-of-photo.png", HuntFixtures.png(extra: [HuntFixtures.pngZTXt("Comment", "FLAG{same-stem-a}")]))
        try write("clean.jpg", jpeg)
        try write("notes.txt", Array("FLAG{plain-text-file}\nnothing hidden, just notes\n".utf8))
        try write("empty.png", [])
        try write(".hidden.png", HuntFixtures.png())
        let ramp = (0..<256).map { UInt8($0) }
        var unknown: [UInt8] = []
        for _ in 0..<8 { unknown += ramp }
        try write("unknown.dat", unknown + Array("FLAG{unknown-binary}".utf8) + ramp)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    func object(_ value: JSONValue?) -> JSONObject {
        if case .object(let o)? = value { return o }
        XCTFail("not an object")
        return JSONObject()
    }

    func rows(_ report: JSONObject) -> [String: JSONObject] {
        guard case .array(let files)? = report["files"] else { return [:] }
        var out: [String: JSONObject] = [:]
        for file in files {
            let row = object(file)
            if case .string(let rel)? = row["rel"] { out[rel] = row }
        }
        return out
    }

    func order(_ report: JSONObject) -> [String] {
        guard case .array(let files)? = report["files"] else { return [] }
        return files.compactMap { file -> String? in
            if case .string(let rel)? = object(file)["rel"] { return rel }
            return nil
        }
    }

    func strings(_ value: JSONValue?) -> [String] {
        guard case .array(let items)? = value else { return [] }
        return items.compactMap { item -> String? in
            if case .string(let s) = item { return s }
            return nil
        }
    }

    func testEveryFileHasARowAndKindsComeFromContent() {
        let report = object(CaseHunt.run(folder: root, rootLabel: "evidence"))
        XCTAssertEqual(
            report.keys,
            [
                "schema_version", "path", "status", "file_count", "seen_count", "skipped_count", "failed_count",
                "duplicate_count", "complete", "flag_count", "flags", "summary", "elapsed_ms", "workers", "budget",
                "notes", "files",
            ])
        XCTAssertEqual(report["schema_version"], .int(2))
        XCTAssertEqual(report["path"], .string("evidence"))
        XCTAssertEqual(report["workers"], .int(1))
        // The order of `sorted(root.rglob("*"))`: by path component, in code point order.
        XCTAssertEqual(
            order(report),
            [
                ".hidden.png", "a/photo.png", "b/photo.png", "blob", "clean.jpg", "copy-of-photo.png", "empty.png",
                "holiday.txt", "notes.txt", "unknown.dat",
            ])
        let rows = rows(report)
        XCTAssertEqual(rows["holiday.txt"]?["kind"], .string("png"))
        XCTAssertEqual(rows["holiday.txt"]?["flags"], JSONValue(["FLAG{misnamed-png}"]))
        XCTAssertEqual(rows["holiday.txt"]?["path"], .string("evidence/holiday.txt"))
        XCTAssertEqual(rows["holiday.txt"]?["name"], .string("holiday.txt"))
        XCTAssertEqual(rows["blob"]?["kind"], .string("jpeg"))
        XCTAssertEqual(rows["blob"]?["flags"], JSONValue(["FLAG{no-extension}"]))
        XCTAssertEqual(rows["unknown.dat"]?["status"], .string("flags"))
        XCTAssertEqual(rows["clean.jpg"]?["status"], .string("empty"))
        XCTAssertEqual(rows["clean.jpg"]?["summary"], .string("no flags  no extract hits"))
        XCTAssertEqual(rows["a/photo.png"]?["name"], .string("photo.png"))

        XCTAssertEqual(rows["notes.txt"]?["status"], .string("skipped"))
        XCTAssertEqual(rows["notes.txt"]?["kind"], .string("text"))
        XCTAssertEqual(rows["notes.txt"]?["reason"], .string("plain text; --include-text hunts it"))
        XCTAssertEqual(rows["notes.txt"]?["summary"], .string("skipped: plain text; --include-text hunts it"))
        XCTAssertEqual(rows["empty.png"]?["reason"], .string("empty file"))
        XCTAssertEqual(rows["empty.png"]?["size"], .int(0))
        XCTAssertEqual(rows[".hidden.png"]?["reason"], .string("hidden file"))
        XCTAssertEqual(rows[".hidden.png"]?["size"], .null)
        XCTAssertEqual(rows[".hidden.png"]?["sha256"], .null)
        XCTAssertFalse(strings(report["flags"]).contains("FLAG{plain-text-file}"))

        XCTAssertEqual(report["seen_count"], .int(10))
        XCTAssertEqual(report["skipped_count"], .int(3))
        XCTAssertEqual(report["failed_count"], .int(0))
        XCTAssertEqual(report["file_count"], .int(7))
        XCTAssertEqual(
            Set(strings(report["flags"])),
            ["FLAG{misnamed-png}", "FLAG{no-extension}", "FLAG{same-stem-a}", "FLAG{same-stem-b}", "FLAG{unknown-binary}"])
        XCTAssertEqual(report["status"], .string("flags"))
        XCTAssertEqual(report["flag_count"], .int(5))
        XCTAssertEqual(report["complete"], .bool(true))
        XCTAssertEqual(report["summary"], .string("5 flags  FLAG{same-stem-a}  3 skipped"))
        XCTAssertEqual(
            strings(report["notes"]),
            [
                "skip .hidden.png: hidden file", "skip empty.png: empty file",
                "skip notes.txt: plain text; --include-text hunts it",
            ])
        XCTAssertEqual(
            rows["clean.jpg"]?.keys,
            [
                "path", "name", "rel", "sha256", "kind", "size", "status", "summary", "hit_count", "info_count",
                "flags", "elapsed_ms", "complete", "duplicate_of",
            ])
        XCTAssertEqual(rows["empty.png"]?.keys.last, "reason")
    }

    func testDuplicatesAreHuntedOnce() {
        let log = ProgressLog()
        let control = RunControl(progress: { stage, _ in log.add(stage) })
        let report = object(CaseHunt.run(folder: root, options: CaseOptions(control: control)))
        let rows = rows(report)
        let dup = object(rows["copy-of-photo.png"].map { JSONValue.object($0) })
        XCTAssertEqual(dup["duplicate_of"], .string("a/photo.png"))
        XCTAssertEqual(dup["flags"], JSONValue(["FLAG{same-stem-a}"]))
        XCTAssertEqual(dup["status"], .string("flags"))
        XCTAssertEqual(dup["summary"], .string("same content as a/photo.png: 1 flag  FLAG{same-stem-a}"))
        XCTAssertEqual(dup["sha256"], rows["a/photo.png"]?["sha256"])
        XCTAssertEqual(dup["elapsed_ms"], .double(0.0))
        XCTAssertEqual(report["duplicate_count"], .int(1))
        XCTAssertEqual(report["path"], .string(root.path))
        // One progress report per hunted file, in order. The copy is not hunted again.
        XCTAssertEqual(
            log.stages, ["a/photo.png", "b/photo.png", "blob", "clean.jpg", "holiday.txt", "unknown.dat"])
    }

    func testIncludeTextHuntsPlainText() {
        let report = object(CaseHunt.run(folder: root, options: CaseOptions(includeText: true)))
        XCTAssertEqual(rows(report)["notes.txt"]?["status"], .string("flags"))
        XCTAssertEqual(rows(report)["notes.txt"]?["kind"], .string("unknown"))
        XCTAssertTrue(strings(report["flags"]).contains("FLAG{plain-text-file}"))
        XCTAssertEqual(report["skipped_count"], .int(2))
    }

    func testFileCapIsANamedSkip() {
        let report = object(CaseHunt.run(folder: root, options: CaseOptions(maxFiles: 2)))
        XCTAssertEqual(report["file_count"], .int(2))
        let capped = rows(report).values.filter { $0["reason"] == .string("file cap 2 reached") }
        XCTAssertEqual(capped.count, 5)
        XCTAssertEqual(report["complete"], .bool(false))
        XCTAssertEqual(report["seen_count"], .int(10))
    }

    func testBudgetReachesEachFile() {
        let report = object(CaseHunt.run(folder: root, options: CaseOptions(wallMs: 7, maxPixels: 1234)))
        let budget = object(report["budget"])
        XCTAssertEqual(budget["wall_ms"], .int(7))
        XCTAssertEqual(budget["max_pixels"], .int(1234))
        XCTAssertEqual(budget.keys.first, "max_input_bytes")
        let lifted = object(CaseHunt.run(folder: root, options: CaseOptions(noBudget: true)))
        XCTAssertEqual(object(lifted["budget"])["wall_ms"], .null)
        XCTAssertEqual(lifted["failed_count"], .int(0))
        XCTAssertEqual(lifted["flag_count"], .int(5))
    }

    func testBadOptionFailsEachFileWithTheReason() {
        let report = object(CaseHunt.run(folder: root, options: CaseOptions(wallMs: 0)))
        XCTAssertEqual(report["failed_count"], .int(7))
        XCTAssertEqual(report["complete"], .bool(false))
        let blob = rows(report)["blob"]
        XCTAssertEqual(blob?["status"], .string("failed"))
        XCTAssertEqual(blob?["error"], .string("BadParameter: --budget-ms must be positive"))
        XCTAssertEqual(blob?["summary"], .string("failed: BadParameter"))
        XCTAssertEqual(blob?["complete"], .bool(false))
        XCTAssertTrue(strings(report["notes"]).contains("failed blob: BadParameter: --budget-ms must be positive"))
        XCTAssertEqual(report["summary"], .string("no files  3 skipped  7 failed"))
    }

    func testMissingFileGetsAFailedRow() {
        let files = [
            CaseFile(url: root.appendingPathComponent("blob"), rel: "blob"),
            CaseFile(url: root.appendingPathComponent("gone.png"), rel: "gone.png"),
        ]
        let report = object(CaseHunt.run(files: files, rootLabel: "picked"))
        XCTAssertEqual(order(report), ["blob", "gone.png"])
        let gone = rows(report)["gone.png"]
        XCTAssertEqual(gone?["status"], .string("failed"))
        XCTAssertEqual(gone?["error"], .string("FileNotFoundError: [Errno 2] No such file or directory: 'picked/gone.png'"))
        XCTAssertEqual(gone?["summary"], .string("failed: FileNotFoundError"))
        XCTAssertEqual(report["failed_count"], .int(1))
        XCTAssertEqual(report["complete"], .bool(false))
        XCTAssertEqual(strings(report["flags"]), ["FLAG{no-extension}"])
    }

    func testCancelledRunKeepsARowForEveryFile() {
        let report = object(CaseHunt.run(folder: root, options: CaseOptions(control: RunControl(isCancelled: { true }))))
        XCTAssertEqual(report["seen_count"], .int(10))
        XCTAssertEqual(report["file_count"], .int(0))
        XCTAssertEqual(report["complete"], .bool(false))
        XCTAssertEqual(rows(report)["blob"]?["reason"], .string("run cancelled"))
        XCTAssertEqual(rows(report)[".hidden.png"]?["reason"], .string("hidden file"))
    }

    func testCancelBetweenFilesStopsTheRun() {
        let log = ProgressLog()
        let control = RunControl(isCancelled: { log.stages.count >= 2 }, progress: { stage, _ in log.add(stage) })
        let report = object(CaseHunt.run(folder: root, options: CaseOptions(control: control)))
        XCTAssertEqual(log.stages, ["a/photo.png", "b/photo.png"])
        XCTAssertEqual(report["complete"], .bool(false))
        XCTAssertEqual(rows(report)["blob"]?["reason"], .string("run cancelled"))
        XCTAssertEqual(rows(report)["a/photo.png"]?["flags"], JSONValue(["FLAG{same-stem-a}"]))
    }

    func testWalkOrderAndLinks() throws {
        let fm = FileManager.default
        let dir = root.deletingLastPathComponent().appendingPathComponent("walk")
        try fm.createDirectory(at: dir.appendingPathComponent("a"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("Zeta"), withIntermediateDirectories: true)
        for rel in ["a/z.png", "a-b.png", "a.b.png", "B.png", "Zeta/t.txt", "caf\u{E9}.png", "z"] {
            try Data([1, 2, 3]).write(to: dir.appendingPathComponent(rel))
        }
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("link.png").path, withDestinationPath: "B.png")
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("dirlink").path, withDestinationPath: "Zeta")
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("broken").path, withDestinationPath: "nowhere")
        // Recorded from the reference: a link to a file is listed, a link to a directory is not entered.
        XCTAssertEqual(
            CaseHunt.walk(dir).map { $0.rel },
            ["B.png", "Zeta/t.txt", "a/z.png", "a-b.png", "a.b.png", "caf\u{E9}.png", "link.png", "z"])
    }

    func testPathLabels() {
        XCTAssertEqual(CaseHunt.join(".", "a/b.png"), "a/b.png")
        XCTAssertEqual(CaseHunt.join("case", "a/b.png"), "case/a/b.png")
        XCTAssertEqual(CaseHunt.join("/", "b.png"), "/b.png")
        XCTAssertEqual(CaseHunt.lastComponent("a/b.png"), "b.png")
        XCTAssertEqual(CaseHunt.lastComponent("b.png"), "b.png")
    }

    func testTextSniff() {
        XCTAssertTrue(CaseHunt.looksLikeText(Array("plain words\nline two\n".utf8)))
        XCTAssertTrue(CaseHunt.looksLikeText(Array("caf\u{E9} au lait\n".utf8)))
        var wide: [UInt8] = [0xFF, 0xFE]
        for b in "wide text in a BOM-marked file".utf8 { wide += [b, 0] }
        XCTAssertTrue(CaseHunt.looksLikeText(wide))
        XCTAssertFalse(CaseHunt.looksLikeText([]))
        XCTAssertFalse(CaseHunt.looksLikeText(Array("abc\u{0}def".utf8)))
        XCTAssertFalse(CaseHunt.looksLikeText((0..<256).map { UInt8($0) }))
        // A multi-byte character cut by the head read is still text.
        XCTAssertTrue(CaseHunt.looksLikeText(Array("plain words caf".utf8) + [0xC3]))
        XCTAssertFalse(CaseHunt.looksLikeText([0xC3] + Array("plain words caf".utf8)))
    }

    func testPythonRepr() {
        XCTAssertEqual(PyRepr.string("plain"), "'plain'")
        XCTAssertEqual(PyRepr.string("it's"), "\"it's\"")
        XCTAssertEqual(PyRepr.string("a'b\"c"), "'a\\'b\"c'")
        XCTAssertEqual(PyRepr.string("tab\there\n"), "'tab\\there\\n'")
        XCTAssertEqual(PyRepr.string("\u{1}\u{7F}\u{E9}\u{FFFD}\u{200B}"), "'\\x01\\x7f\u{E9}\u{FFFD}\\u200b'")
    }
}
