import XCTest

@testable import VeilScanCore

final class ScanSpatialTests: XCTestCase {
    private typealias F = ScanSpatialFixture

    private static let names = [
        "chi_square", "rs_analysis", "sample_pairs", "bitplane", "histogram", "patchwork", "srm", "color_spaces",
        "reconstruction", "higher_order", "jpeg_ela",
    ]

    func testDetectorListsAreInRegistryOrder() {
        let all = SpatialDetectors.all + ResidualDetectors.all
        XCTAssertEqual(all.map(\.name), Self.names)
        XCTAssertEqual(SpatialDetectors.all.map(\.tier), [String](repeating: "fast", count: 6))
        XCTAssertEqual(ResidualDetectors.all.map(\.tier), [String](repeating: "residual", count: 5))
    }

    /// Compare one extras value. Numbers must keep their kind (int or float) and agree
    /// to 1e-9 relative.
    private func sameExtra(_ got: JSONValue, _ want: JSONValue) -> Bool {
        switch (got, want) {
        case (.int(let a), .int(let b)): return a == b
        case (.double(let a), .double(let b)): return F.close(a, b, 1e-9)
        case (.double(let a), .int(let b)): return a == Double(b)
        case (.array(let a), .array(let b)):
            return a.count == b.count && zip(a, b).allSatisfy { sameExtra($0, $1) }
        case (.object(let a), .object(let b)):
            return a.pairs.map(\.0) == b.pairs.map(\.0)
                && zip(a.pairs, b.pairs).allSatisfy { sameExtra($0.1, $1.1) }
        default: return got == want
        }
    }

    private func check(
        _ result: DetectionResult, _ want: JSONValue, _ label: String, file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let name = want["detector"]?.stringValue ?? ""
        let tag = "\(label) \(name)"
        XCTAssertEqual(result.detector, name, tag, file: file, line: line)
        let score = want["score_full"]?.doubleValue ?? .nan
        let confidence = want["confidence_full"]?.doubleValue ?? .nan
        XCTAssertTrue(
            (result.score.isNaN && score.isNaN) || abs(result.score - score) <= 1e-9,
            "\(tag): score \(result.score) want \(score)", file: file, line: line)
        XCTAssertTrue(
            F.close(result.confidence, confidence, 1e-9), "\(tag): confidence \(result.confidence) want \(confidence)",
            file: file, line: line)
        XCTAssertEqual(result.explanation, want["explanation"]?.stringValue, tag, file: file, line: line)
        XCTAssertEqual(result.skipped, want["skipped"]?.boolValue, tag, file: file, line: line)
        XCTAssertEqual(result.tier, want["tier"]?.stringValue, tag, file: file, line: line)
        XCTAssertEqual(result.heatmap != nil, want["has_heatmap"]?.boolValue, tag, file: file, line: line)
        let wantExtras = want["extras"]?.objectValue ?? JSONObject()
        XCTAssertEqual(result.extras.pairs.map(\.0), wantExtras.pairs.map(\.0), tag, file: file, line: line)
        for (key, value) in result.extras.pairs {
            guard let expected = wantExtras[key] else { continue }
            XCTAssertTrue(
                sameExtra(value, expected), "\(tag): extras[\(key)] \(value) want \(expected)", file: file, line: line)
        }
        if let heatmap = result.heatmap, let sum = want["hm_sum"]?.doubleValue {
            XCTAssertTrue(
                F.close(NP.sum(heatmap.data), sum, 1e-9), "\(tag): heatmap sum \(NP.sum(heatmap.data)) want \(sum)",
                file: file, line: line)
        }
        // The rounded public form must agree too, except where rounding sits on a tie.
        if let rounded = want["score"]?.doubleValue, let got = result.toJSON()["score"]?.doubleValue {
            XCTAssertTrue(F.close(got, rounded, 1.5e-6), "\(tag): rounded score", file: file, line: line)
        }
    }

    /// Every detector, plus a second error-level detector fed the reference encoder's
    /// recompressed pixels, which checks the error-level arithmetic on its own.
    private func detectors(recon: [UInt8]?) -> [any Detector] {
        var list = SpatialDetectors.all + ResidualDetectors.all
        if let recon {
            list.append(
                JpegELADetector(
                    quality: 95,
                    roundtrip: { rgb, _ in
                        Raster(width: rgb.width, height: rgb.height, channels: 3, pixels: recon)
                    }))
        }
        return list
    }

    func testDetectorsMatchReferenceOnGeneratedImages() throws {
        let images = try F.load("detectors.json")["images"]?.arrayValue ?? []
        XCTAssertEqual(images.count, 11)
        var checked = 0
        for entry in images {
            let kind = entry["kind"]?.stringValue ?? ""
            let w = entry["w"]?.intValue ?? 0
            let h = entry["h"]?.intValue ?? 0
            let seed = entry["seed"]?.intValue ?? 0
            let label = "\(kind) \(w)x\(h)"
            let image = F.image(kind: kind, width: w, height: h, seed: seed)
            let recon = entry["recon"].map { F.ints($0).map { UInt8($0) } }
            if let recon {
                XCTAssertEqual(JPEGCodec.roundtrip(image, quality: 95).pixels, recon, label)
            }
            var expected: [String: JSONValue] = [:]
            for r in entry["results"]?.arrayValue ?? [] { expected[r["detector"]?.stringValue ?? ""] = r }
            for detector in detectors(recon: recon) {
                guard let want = expected[detector.name] else {
                    XCTFail("\(label): no expectation for \(detector.name)")
                    continue
                }
                check(detector.analyze(image, context: AnalyzeContext()), want, label)
                checked += 1
            }
            for want in entry["ela_quality"]?.arrayValue ?? [] {
                let quality = want["extras"]?["jpeg_q"]?.intValue ?? 0
                let probe = JpegELADetector(quality: quality)
                check(probe.analyze(image, context: AnalyzeContext()), want, "\(label) Q=\(quality)")
                checked += 1
            }

            let d = entry["dsp"]
            let gray = DSP.toGray(image)
            let kv = DSP.kvResidual(gray).data
            let ycc = DSP.rgbToYCbCr(image)
            let hsv = DSP.rgbToHSV(image)
            let values: [(String, Double)] = [
                ("jpeg_blockiness", DSP.jpegBlockiness(image)), ("gray_entropy", DSP.entropy(gray.data)),
                ("kv_kurtosis", DSP.kurtosis(kv)),
                ("hp_skewness", DSP.skewness(DSP.highpassResidual(gray, ksize: 5).data)),
                ("kv_lap_nll", DSP.laplacianNegLogLike(kv)),
                ("haar_hh_abs", NP.sum(DSP.haarDWT2(gray).hh.data.map { abs($0) })), ("cb_sum", NP.sum(ycc.cb.data)),
                ("s_sum", NP.sum(hsv.s.data)),
            ]
            for (key, got) in values {
                let want = d?[key]?.doubleValue ?? .nan
                XCTAssertTrue(F.close(got, want, 1e-9), "\(label) \(key): got \(got) want \(want)")
            }
            XCTAssertEqual(DSP.jpegLike(image), d?["jpeg_like"]?.boolValue, label)
        }
        XCTAssertEqual(checked, 11 * 11 + 4 + 11 * 2)
    }

    func testDetectorsMatchReferenceOnSpecimenCrop() throws {
        let entry = try F.load("detectors.json")["specimen_crop"]
        let decoded = try PNG.decode(Repo.bytes("examples/specimen-hello.png"))
        let full = decoded.rgb()
        let x0 = entry?["x0"]?.intValue ?? 0
        let y0 = entry?["y0"]?.intValue ?? 0
        let x1 = entry?["x1"]?.intValue ?? 0
        let y1 = entry?["y1"]?.intValue ?? 0
        let crop = full.cropped(x0: x0, y0: y0, x1: x1, y1: y1)
        var expected: [String: JSONValue] = [:]
        for r in entry?["results"]?.arrayValue ?? [] { expected[r["detector"]?.stringValue ?? ""] = r }
        XCTAssertEqual(expected.count, 11)
        XCTAssertEqual(F.fnv(JPEGCodec.roundtrip(crop, quality: 95).pixels), entry?["recon_hash"]?.stringValue)
        for detector in detectors(recon: nil) {
            guard let want = expected[detector.name] else {
                XCTFail("no expectation for \(detector.name)")
                continue
            }
            check(detector.analyze(crop, context: AnalyzeContext()), want, "specimen crop")
        }
    }

    func testSmallAndUnusualInputs() {
        let context = AnalyzeContext()
        let one = Raster(width: 1, height: 1, channels: 3, pixels: [10, 20, 30])
        XCTAssertTrue(RSAnalysisDetector().analyze(one, context: context).score.isNaN)
        XCTAssertTrue(PatchworkDetector().analyze(one, context: context).score.isNaN)
        let pairs = SamplePairDetector().analyze(one, context: context)
        XCTAssertTrue(pairs.skipped)
        XCTAssertEqual(pairs.explanation, "image too small for sample pairs")
        let order = HigherOrderDetector().analyze(one, context: context)
        XCTAssertTrue(order.skipped)
        XCTAssertEqual(order.explanation, "too small")

        // A gray raster is read as three equal channels, except by the color detector.
        let grayPixels = F.lcgBytes(seed: 3, count: 40 * 36)
        let gray = Raster(width: 40, height: 36, channels: 1, pixels: grayPixels)
        let rgb = Raster(width: 40, height: 36, channels: 3, pixels: grayPixels.flatMap { [$0, $0, $0] })
        for detector in SpatialDetectors.all + ResidualDetectors.all {
            let a = detector.analyze(gray, context: context)
            if detector.name == "color_spaces" {
                XCTAssertTrue(a.skipped)
                XCTAssertEqual(a.explanation, "need RGB")
                continue
            }
            let b = detector.analyze(rgb, context: context)
            XCTAssertEqual(a.score.bitPattern, b.score.bitPattern, detector.name)
            XCTAssertEqual(a.explanation, b.explanation, detector.name)
        }
    }

    func testErrorLevelDetectorReportsRoundtripFailure() {
        struct Broken: Error, CustomStringConvertible {
            var description: String { "no codec" }
        }
        let image = F.image(kind: "formula", width: 16, height: 16, seed: 0)
        let failing = JpegELADetector(quality: 90, roundtrip: { _, _ in throw Broken() })
        let result = failing.analyze(image, context: AnalyzeContext())
        XCTAssertTrue(result.skipped)
        XCTAssertEqual(result.explanation, "JPEG ELA unavailable: no codec")
        XCTAssertEqual(result.tier, "residual")
        XCTAssertEqual(failing.quality, 90)

        // An identical recompression has no error signal at all.
        let same = JpegELADetector(roundtrip: { rgb, _ in rgb })
        let flat = same.analyze(image, context: AnalyzeContext())
        XCTAssertFalse(flat.skipped)
        XCTAssertEqual(flat.extras["jpeg_q"]?.intValue, 95)
    }

    func testPermutationNullIsDeterministic() {
        let gray = DSP.toGray(F.image(kind: "lcg", width: 24, height: 20, seed: 4))
        let a = PatchworkDetector.permutationNull(gray, pairs: 64, permutations: 16, seed: 20_260_822 + 480)
        let b = PatchworkDetector.permutationNull(gray, pairs: 64, permutations: 16, seed: 20_260_822 + 480)
        XCTAssertEqual(String(describing: a), String(describing: b))
    }
}
