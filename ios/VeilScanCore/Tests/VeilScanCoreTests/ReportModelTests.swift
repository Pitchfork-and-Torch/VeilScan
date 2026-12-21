import XCTest

@testable import VeilScanCore

final class ReportModelTests: XCTestCase {
    func testScanSummaryReadsTheReportFields() throws {
        let json = try JSONValue.parse(
            """
            {"present": true, "score": 0.8125, "threshold": 0.5, "confidence": 0.7, "uncertainty": 0.1,
             "family_hint": "lsb", "explanation": "LSB planes look written.", "active": 2, "skipped": 1,
             "detectors": [
               {"detector": "chi_square", "score": 0.4, "confidence": 0.6, "explanation": "a", "skipped": false, "tier": "fast"},
               {"detector": "rs_analysis", "score": 0.9, "confidence": 0.8, "explanation": "b", "skipped": false, "tier": "fast"},
               {"detector": "latent", "score": 0.0, "confidence": 0.0, "explanation": "no model", "skipped": true, "tier": "deep"}
             ]}
            """)
        let document = try ReportDocument(kind: .scan, json: json)
        let scan = try XCTUnwrap(document.scan)
        XCTAssertTrue(scan.present)
        XCTAssertEqual(scan.score, 0.8125)
        XCTAssertEqual(scan.familyHint, "lsb")
        XCTAssertEqual(scan.ranked.map(\.name), ["rs_analysis", "chi_square"])
        XCTAssertEqual(scan.skippedDetectors.map(\.name), ["latent"])
        XCTAssertTrue(document.jsonText.hasSuffix("}\n"))
        XCTAssertEqual(try JSONValue.parse(document.jsonText), json)
    }

    func testScanWithoutAVerdictIsRefused() throws {
        let json = try JSONValue.parse(#"{"score": 0.5}"#)
        XCTAssertThrowsError(try ReportDocument(kind: .scan, json: json))
        XCTAssertThrowsError(try ReportDocument(kind: .hunt, json: .array([])))
    }

    func testHuntSummaryPutsHitsFirstAndKeepsEngineOrder() throws {
        let json = try JSONValue.parse(
            """
            {"status": "flags", "summary": "1 flag", "complete": false, "hit_count": 2, "info_count": 1,
             "flag_count": 1, "flags": ["flag{a}"], "elapsed_ms": 12.5, "notes": ["budget: zsteg skipped (wall clock)"],
             "kind": "png", "size": 2048,
             "budget": {"limits": {"wall_ms": 20000, "max_pixels": null}, "spent": {"inflated": 10},
                        "skipped": [{"what": "zsteg", "why": "wall clock"}]},
             "findings": [
               {"id": "f1", "tier": "info", "family": "container", "method": "png:tEXt", "text": "Software", "confidence": 0.2, "evidence": "e1", "flag_hit": false},
               {"id": "f10", "tier": "hit", "family": "lsb", "method": "rgb-msb", "text": "flag{a}", "confidence": 0.9, "evidence": "e2", "flag_hit": true},
               {"id": "f2", "tier": "hit", "family": "trailer", "method": "after-iend", "text": "x", "confidence": 0.8, "evidence": "e3", "flag_hit": false}
             ]}
            """)
        let hunt = try XCTUnwrap(try ReportDocument(kind: .hunt, json: json).hunt)
        XCTAssertEqual(hunt.findings.map(\.id), ["f10", "f2", "f1"])
        XCTAssertFalse(hunt.complete)
        XCTAssertEqual(hunt.flags, ["flag{a}"])
        let budget = try XCTUnwrap(hunt.budget)
        XCTAssertEqual(budget.skipped, [BudgetSummary.Pair(name: "zsteg", value: "wall clock")])
        XCTAssertEqual(budget.limits.map(\.name), ["wall_ms", "max_pixels"])
        XCTAssertEqual(budget.limits.map(\.value), ["20000", "none"])
        XCTAssertEqual(budget.spent.map(\.value), ["10"])
    }

    func testCaseSummaryReadsFilesAndTopLevelCaps() throws {
        let json = try JSONValue.parse(
            """
            {"status": "findings", "summary": "2 files", "complete": true, "file_count": 1, "seen_count": 2,
             "skipped_count": 1, "failed_count": 0, "duplicate_count": 0, "flags": [], "elapsed_ms": 1500.0,
             "notes": [], "budget": {"max_files": 2000, "max_file_bytes": 268435456},
             "files": [
               {"rel": "a/one.png", "name": "one.png", "status": "findings", "summary": "s", "hit_count": 1,
                "info_count": 0, "flags": [], "complete": true, "kind": "png", "size": 10},
               {"rel": "notes.txt", "name": "notes.txt", "status": "skipped", "reason": "plain text"}
             ]}
            """)
        let body = try XCTUnwrap(try ReportDocument(kind: .caseReport, json: json).caseBody)
        XCTAssertEqual(body.files.count, 2)
        XCTAssertEqual(body.files[0].rel, "a/one.png")
        XCTAssertEqual(body.files[1].reason, "plain text")
        XCTAssertEqual(body.budget?.limits.map(\.name), ["max_files", "max_file_bytes"])
        XCTAssertEqual(body.budget?.skipped.count, 0)
    }

    func testBatchAndDecodeSummaries() throws {
        let batch = try JSONValue.parse(
            """
            [{"path": "dir/a.png", "present": true, "score": 0.9, "confidence": 0.5, "uncertainty": 0.1, "policy": "generator"},
             {"path": "b.heic", "present": false, "score": 0.0, "confidence": 0.0, "uncertainty": 0.0, "policy": null, "error": "cannot identify image file"}]
            """)
        let rows = try ReportDocument(kind: .batch, json: batch).batch
        XCTAssertEqual(rows.map(\.name), ["a.png", "b.heic"])
        XCTAssertEqual(rows[1].error, "cannot identify image file")

        let decode = try JSONValue.parse(
            """
            {"found": true, "family": "lsb", "text": "HELLO", "layout": "rgb-msb", "confidence": 0.93, "kind": "png",
             "notes": ["n"], "hotspots": [{"x": 1, "y": 2, "w": 64, "h": 64, "corr": 0.25}],
             "candidates": [{"layout": "rgb-msb", "text": "HELLO", "score": 0.93, "family": "lsb", "framed": true}]}
            """)
        let body = try XCTUnwrap(try ReportDocument(kind: .decode, json: decode).decode)
        XCTAssertEqual(body.text, "HELLO")
        XCTAssertEqual(body.hotspots, ["x=1 y=2 64x64  corr 0.250"])
        XCTAssertEqual(body.candidates.first?.framed, true)
    }

    func testFormats() {
        XCTAssertEqual(ReportFormat.number(0.12345), "0.123")
        XCTAssertEqual(ReportFormat.elapsed(3.04), "3.0 s")
        XCTAssertEqual(ReportFormat.elapsed(125), "2:05")
        XCTAssertEqual(ReportFormat.milliseconds(12.4), "12 ms")
        XCTAssertEqual(ReportFormat.milliseconds(2500), "2.50 s")
        XCTAssertEqual(ReportFormat.bytes(512), "512 B")
        XCTAssertEqual(ReportFormat.bytes(1536), "1.5 KB")
        XCTAssertEqual(ReportFormat.bytes(5 * 1024 * 1024), "5.0 MB")
        XCTAssertEqual(ReportFormat.statusTitle("flags"), "Flags")
        XCTAssertEqual(ReportFormat.statusTitle("partial"), "Partial")
        XCTAssertEqual(ReportFormat.statusTitle(""), "Result")
    }

    func testBudgetFieldAndExportName() throws {
        XCTAssertNil(try WorkRequest.parseBudget("  "))
        XCTAssertEqual(try WorkRequest.parseBudget(" 1500 "), 1500)
        XCTAssertThrowsError(try WorkRequest.parseBudget("0"))
        XCTAssertThrowsError(try WorkRequest.parseBudget("fast"))
        let one = WorkRequest(mode: .hunt, items: [WorkItem(name: "a.png", source: .bytes([1]))])
        XCTAssertEqual(one.exportName(), "a.png-hunt.json")
        let many = WorkRequest(
            mode: .casework,
            items: [WorkItem(name: "a.png", source: .bytes([1])), WorkItem(name: "b.png", source: .bytes([2]))])
        XCTAssertEqual(many.exportName(), "veilscan-case.json")
    }
}
