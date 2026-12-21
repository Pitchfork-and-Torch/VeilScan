import Foundation
import XCTest

@testable import VeilScanCore

/// Fusion on hand-built detector results, JPEG marker facts, and the window selection of
/// the deep detectors. The cases follow the reference test suite; expected values were
/// recorded from it.
final class ScanEngineFusionTests: XCTestCase {
    static let fusion: JSONValue = try! ScanFixtures.json("fusion.json")
    static let jpeg: JSONValue = try! ScanFixtures.json("jpeg_meta.json")

    private func result(_ name: String, _ score: Double, _ confidence: Double = 0.9, skipped: Bool = false)
        -> DetectionResult
    {
        DetectionResult(
            detector: name, score: score, confidence: confidence, explanation: "x", skipped: skipped, tier: "deep")
    }

    private func mix(_ value: JSONValue?) -> FusionConfig {
        var m = FusionConfig()
        guard let object = value?.objectValue else { return m }
        for key in object.keys {
            let v = object[key]!
            switch key {
            case "mode": m.mode = v.stringValue!
            case "t_lsb": m.tLSB = v.doubleValue!
            case "t_freq": m.tFreq = v.doubleValue!
            case "t_class": m.tClass = v.doubleValue!
            case "peak": m.peak = v.doubleValue!
            case "top_k": m.topK = v.intValue!
            case "uncertainty": m.uncertainty = v.stringValue!
            case "jpeg_like": m.jpegLike = v.boolValue!
            case "jpeg_freq_weight": m.jpegFreqWeight = v.doubleValue!
            case "operating_point_id": m.operatingPointID = v.stringValue
            default: XCTFail("unmapped mix key \(key)")
            }
        }
        return m
    }

    private func run(_ name: String) throws -> (EnsembleResult, JSONValue) {
        let c = try XCTUnwrap(Self.fusion.arrayValue?.first { $0["name"]?.stringValue == name }, name)
        let results = c["results"]!.arrayValue!.map { r in
            DetectionResult(
                detector: r["detector"]!.stringValue!, score: r["score"]!.doubleValue!,
                confidence: r["confidence"]!.doubleValue!, explanation: "x", skipped: r["skipped"]!.boolValue!,
                tier: r["tier"]!.stringValue!)
        }
        var weights = VeilConfig.default.weights
        if let given = c["weights"]?.objectValue {
            weights = [:]
            for key in given.keys { weights[key] = given[key]!.doubleValue! }
        }
        var m = mix(c["mix"])
        // With no threshold of its own, the class threshold of a mix is the decision threshold.
        if c["mix"]?["t_class"] == nil { m.tClass = c["threshold"]!.doubleValue! }
        let fused = Ensemble.fuse(
            results, weights: weights, threshold: c["threshold"]!.doubleValue!,
            imageShape: ScanFixtures.ints(c["shape"]), peakOK: VeilConfig.default.peakOK, mix: m)
        return (fused, c)
    }

    func testEveryRecordedFusionCase() throws {
        let names = Self.fusion.arrayValue!.map { $0["name"]!.stringValue! }
        XCTAssertEqual(names.count, 13)
        for name in names {
            let (fused, c) = try run(name)
            var got = try XCTUnwrap(fused.toJSON().objectValue)
            got["detectors"] = nil
            XCTAssertEqual(JSONValue.object(got), c["expect"], name)
            let raw = c["expect_raw"]!
            XCTAssertEqual(fused.score, raw["score"]!.doubleValue!, accuracy: 1e-15, name)
            XCTAssertEqual(fused.confidence, raw["confidence"]!.doubleValue!, accuracy: 1e-15, name)
            XCTAssertEqual(fused.uncertainty, raw["uncertainty"]!.doubleValue!, accuracy: 1e-15, name)
        }
    }

    func testFusePeakNotDrowned() throws {
        let (r, _) = try run("peak_not_drowned")
        XCTAssertGreaterThan(r.score, 0.62)
        XCTAssertTrue(r.present)
    }

    func testSchemaVersionIs5() {
        XCTAssertEqual(ScanSchema.version, 5)
    }

    func testLegacyFamilyHintLSB() throws {
        let (r, _) = try run("legacy_family_hint_lsb")
        XCTAssertEqual(r.lsbScore, 0.91)
        XCTAssertEqual(r.freqScore, 0.12)
        let js = r.toJSON()
        XCTAssertEqual(js["schema_version"], .int(5))
        XCTAssertNotNil(js["jpeg_container"])
        XCTAssertNotNil(js["jpeg_freq_weight"])
        XCTAssertEqual(js["policy"]?.stringValue, "generator")
        XCTAssertNotNil(js["jpeg_like"])
        XCTAssertNotNil(js["family_hint"])
    }

    func testSpecialistOR() throws {
        let (lsb, _) = try run("specialist_or_lsb")
        XCTAssertTrue(lsb.present)
        XCTAssertEqual(lsb.familyHint, "lsb")
        let (mixed, _) = try run("specialist_or_mixed")
        XCTAssertTrue(mixed.present)
        XCTAssertEqual(mixed.familyHint, "mixed")
        let (quiet, _) = try run("specialist_or_quiet_cover")
        XCTAssertFalse(quiet.present)
        XCTAssertEqual(quiet.familyHint, "none")
    }

    func testSkippedSpecialistsAreZero() throws {
        let (r, _) = try run("skipped_specialists_are_zero")
        XCTAssertEqual(r.lsbScore, 0.0)
        XCTAssertEqual(r.freqScore, 0.0)
        XCTAssertTrue(r.present)
        XCTAssertEqual(r.familyHint, "classical")
    }

    func testJPEGLikePullsTowardFreq() throws {
        let (on, _) = try run("jpeg_like_pulls_toward_freq")
        let (off, _) = try run("jpeg_like_off")
        XCTAssertTrue(on.jpegLike)
        XCTAssertGreaterThan(on.score, off.score)
        XCTAssertEqual(on.freqScore, 0.90)
    }

    func testNoUsableDetector() throws {
        let (r, _) = try run("no_active")
        XCTAssertFalse(r.present)
        XCTAssertEqual(r.explanation, "No detector produced a usable score.")
        XCTAssertEqual(r.uncertainty, 1.0)
        XCTAssertEqual(r.skipped, 2)
        let empty = Ensemble.fuse([], weights: [:], threshold: 0.5, imageShape: [], peakOK: [])
        XCTAssertEqual(empty.active, 0)
        XCTAssertEqual(empty.familyHint, "none")
    }

    func testPeakHeadsComeFromTheConfiguration() {
        // The same results fuse differently when the list of peak-eligible heads changes.
        let crowd = [result("srm", 0.95, 0.7), result("dct", 0.30, 0.8), result("dft", 0.20, 0.65)]
        let weights = VeilConfig.default.weights
        let a = Ensemble.fuse(
            crowd, weights: weights, threshold: 0.5, imageShape: [8, 8, 3], peakOK: VeilConfig.default.peakOK)
        let b = Ensemble.fuse(crowd, weights: weights, threshold: 0.5, imageShape: [8, 8, 3], peakOK: ["srm"])
        XCTAssertLessThan(a.score, 0.5)
        XCTAssertGreaterThan(b.score, a.score + 0.2)
    }

    // MARK: JPEG markers

    func testPNGIsNotJPEG() throws {
        let data = try ScanFixtures.bytes("images/cover_64.png")
        XCTAssertFalse(JPEGMeta.isJPEG(data))
        let info = JPEGMeta.inspect(data)
        XCTAssertFalse(info.container)
        XCTAssertNil(info.qualityEst)
        XCTAssertEqual(JPEGMeta.inspect(nil), JPEGInfo())
        XCTAssertEqual(JPEGMeta.inspect([0xFF, 0xD8]), JPEGMeta.inspect([0xFF, 0xD8]))
    }

    func testJPEGFactsMatchRecordedFiles() throws {
        let files = Self.jpeg["files"]!.arrayValue!
        XCTAssertEqual(files.count, 5)
        for f in files {
            let name = f["file"]!.stringValue!
            let info = JPEGMeta.inspect(try ScanFixtures.bytes(name))
            let want = f["info"]!
            XCTAssertEqual(info.container, want["container"]?.boolValue, name)
            XCTAssertEqual(info.qualityEst, want["quality_est"]?.intValue, name)
            XCTAssertEqual(info.subsampling, want["subsampling"]?.stringValue, name)
            XCTAssertEqual(info.components, want["components"]?.intValue, name)
            XCTAssertEqual(info.progressive, want["progressive"]?.boolValue, name)
            XCTAssertEqual(info.lumaQ34, want["luma_q_34"]?.intValue, name)
            XCTAssertEqual(info.lumaQ43, want["luma_q_43"]?.intValue, name)
        }
        // IJG standard luma, unscaled at quality 50.
        let q50 = JPEGMeta.inspect(try ScanFixtures.bytes("q50_444.jpg"))
        let q90 = JPEGMeta.inspect(try ScanFixtures.bytes("q90_420.jpg"))
        XCTAssertEqual(q50.lumaQ34, 51)
        XCTAssertEqual(q50.lumaQ43, 56)
        XCTAssertEqual(q50.qualityEst, 50)
        XCTAssertGreaterThan(q90.qualityEst!, q50.qualityEst!)
        XCTAssertGreaterThanOrEqual(q50.lumaQ34!, q90.lumaQ34!)
    }

    func testJPEGFreqWeight() {
        XCTAssertEqual(JPEGMeta.freqWeight(nil, jpegLike: false), 0.0)
        let w50 = JPEGMeta.freqWeight(50, jpegLike: true)
        let w70 = JPEGMeta.freqWeight(70, jpegLike: true)
        let w90 = JPEGMeta.freqWeight(90, jpegLike: true)
        XCTAssertEqual(w50, 0.70)
        XCTAssertEqual(w90, 0.25)
        XCTAssertGreaterThan(w50, w70)
        XCTAssertGreaterThan(w70, w90)
        XCTAssertEqual(JPEGMeta.freqWeight(nil, jpegLike: true, blockiness: 1.25), 0.70)
        XCTAssertEqual(JPEGMeta.freqWeight(nil, jpegLike: true, blockiness: 1.12), 0.50)
        XCTAssertEqual(JPEGMeta.freqWeight(nil, jpegLike: true, blockiness: 1.00), 0.25)
        for w in Self.jpeg["weights"]!.arrayValue! {
            let got = JPEGMeta.freqWeight(
                w["q"]?.intValue, jpegLike: w["like"]!.boolValue!, blockiness: w["blockiness"]!.doubleValue!)
            XCTAssertEqual(got, w["w"]!.doubleValue!, accuracy: 1e-15, "\(w)")
        }
    }

    // MARK: Deep detector windows

    func testNativeWindowsExact128IsOne() {
        let rgb = Raster(width: 128, height: 128, channels: 3)
        let wins = DeepWindows.nativeWindows(rgb)
        XCTAssertEqual(wins.count, 1)
        XCTAssertEqual(wins[0], rgb)
    }

    func testNativeWindowsSmallResizes() {
        let wins = DeepWindows.nativeWindows(Raster(width: 80, height: 64, channels: 3))
        XCTAssertEqual(wins.count, 1)
        XCTAssertEqual([wins[0].width, wins[0].height, wins[0].channels], [128, 128, 3])
    }

    func testNativeWindows256IsFiveUnique() {
        var rgb = Raster(width: 256, height: 256, channels: 3)
        rgb.pixels[rgb.index(0, 0)] = 1
        rgb.pixels[rgb.index(255, 0)] = 2
        rgb.pixels[rgb.index(0, 255)] = 3
        rgb.pixels[rgb.index(255, 255)] = 4
        rgb.pixels[rgb.index(128, 128)] = 5
        let wins = DeepWindows.nativeWindows(rgb)
        XCTAssertEqual(wins.count, 5)
        XCTAssertTrue(wins.allSatisfy { $0.width == 128 && $0.height == 128 && $0.channels == 3 })
        let keys = Set(
            wins.map { w in
                [w.pixels[w.index(0, 0)], w.pixels[w.index(127, 0)], w.pixels[w.index(0, 127)], w.pixels[w.index(127, 127)]]
            })
        XCTAssertEqual(keys.count, 5)
        // Corners first, center last; a strip one window tall gives three windows.
        XCTAssertEqual(wins[0].pixels[0], 1)
        XCTAssertEqual(wins[4].pixels[wins[4].index(64, 64)], 5)
        XCTAssertEqual(DeepWindows.nativeWindows(Raster(width: 300, height: 128, channels: 3)).count, 3)
    }

    func testPlanarLayout() {
        var w = Raster(width: 128, height: 128, channels: 3)
        w.pixels[w.index(5, 2, 0)] = 255
        w.pixels[w.index(5, 2, 1)] = 51
        w.pixels[w.index(5, 2, 2)] = 1
        let t = DeepWindows.planar(w)
        let n = 128 * 128
        XCTAssertEqual(t.count, 3 * n)
        XCTAssertEqual(t[2 * 128 + 5], 1.0)
        XCTAssertEqual(t[n + 2 * 128 + 5], Float(51) / 255)
        XCTAssertEqual(t[2 * n + 2 * 128 + 5], Float(1) / 255)
        XCTAssertEqual(t.filter { $0 != 0 }.count, 3)
    }

    private struct FixedRunner: DeepModelRunner {
        var values: [Float]
        func logits(for windows: [[Float]]) throws -> [Float] {
            Array(values.prefix(windows.count))
        }
    }

    private struct FailingRunner: DeepModelRunner {
        struct Failure: Error, CustomStringConvertible {
            var description: String { "model unavailable" }
        }
        func logits(for windows: [[Float]]) throws -> [Float] {
            throw Failure()
        }
    }

    func testDeepDetectorsSkipWithoutNetwork() {
        let image = Raster(width: 64, height: 64, channels: 3)
        let a = ResidualCNNDetector().analyze(image, context: AnalyzeContext())
        XCTAssertTrue(a.skipped)
        XCTAssertEqual(a.explanation, "no checkpoints/residual_cnn.pt (train with scripts/train_lite.py)")
        XCTAssertEqual(a.tier, "deep")
        let b = FSNetLiteDetector().analyze(image, context: AnalyzeContext())
        XCTAssertTrue(b.skipped)
        XCTAssertEqual(b.explanation, "no checkpoints/fsnet_lite.pt (train with scripts/train_lite.py)")
        let failed = FSNetLiteDetector(runner: FailingRunner()).analyze(image, context: AnalyzeContext())
        XCTAssertTrue(failed.skipped)
        XCTAssertEqual(failed.explanation, "crashed: model unavailable")
    }

    func testDeepDetectorAveragesSigmoidOverWindows() {
        let logits: [Float] = [0.0, 2.0, -1.0, 4.0, -3.0]
        let image = Raster(width: 256, height: 200, channels: 3)
        let d = FSNetLiteDetector(runner: FixedRunner(values: logits), checkpointDirectory: "models")
        let r = d.analyze(image, context: AnalyzeContext())
        var sum: Float = 0
        for z in logits { sum += 1 / (1 + Float(Foundation.exp(Double(-z)))) }
        XCTAssertEqual(r.score, Double(sum / 5), accuracy: 1e-6)
        XCTAssertEqual(r.confidence, 0.75)
        XCTAssertFalse(r.skipped)
        XCTAssertEqual(r.extras["n_windows"], .int(5))
        XCTAssertEqual(r.extras["ckpt"], .string("models/fsnet_lite.pt"))
        XCTAssertEqual(r.extras.keys, ["ckpt", "n_windows"])
        XCTAssertEqual(r.explanation, "FSNet-lite (ASPM+DMSA) p=0.536 from fsnet_lite.pt windows=5.")

        let one = ResidualCNNDetector(runner: FixedRunner(values: [0.0]))
            .analyze(Raster(width: 128, height: 128, channels: 3), context: AnalyzeContext())
        XCTAssertEqual(one.score, 0.5)
        XCTAssertEqual(one.confidence, 0.7)
        XCTAssertEqual(one.explanation, "Residual CNN (YeNet/SRNet-lite) p=0.500 from residual_cnn.pt windows=1.")
        XCTAssertEqual(one.extras["ckpt"], .string("residual_cnn.pt"))
    }

    // MARK: Registry

    func testRegistryOrderAndTiers() throws {
        let all = DetectorRegistry.all()
        let names = all.map { $0.name }
        XCTAssertEqual(names.count, 24)
        XCTAssertEqual(names, names.sorted())
        for n in [
            "chi_square", "rs_analysis", "dct", "dwt", "srm", "fsnet_lite", "wmd", "jpeg_ela", "tree_ring_inversion",
            "gaussian_shading",
        ] {
            XCTAssertTrue(names.contains(n), n)
        }
        XCTAssertEqual(Set(names), Set(VeilConfig.default.weights.keys).union(["tree_ring_inversion", "gaussian_shading"]))

        let fast = try DetectorRegistry.select(all, tier: "fast")
        XCTAssertTrue(fast.allSatisfy { $0.tier == "fast" })
        let frequency = try DetectorRegistry.select(all, tier: "frequency")
        XCTAssertEqual(Set(frequency.map { $0.tier }), ["fast", "frequency", "residual"])
        XCTAssertEqual(try DetectorRegistry.select(all, tier: "all").count, 24)
        XCTAssertEqual(try DetectorRegistry.select(all, names: [" dct", "dwt ", "nope"]).map { $0.name }, ["dct", "dwt"])
        XCTAssertThrowsError(try DetectorRegistry.select(all, tier: "quick")) { error in
            XCTAssertEqual("\(error)", "unknown tier quick")
        }
    }

    func testJPEGProbeQualityComesFromTheConfiguration() {
        let probe = DetectorRegistry.all(jpegQualityProbe: 71).compactMap { $0 as? JpegELADetector }
        XCTAssertEqual(probe.count, 1)
        XCTAssertEqual(probe.first?.quality, 71)
        let standard = DetectorRegistry.all().compactMap { $0 as? JpegELADetector }
        XCTAssertEqual(standard.first?.quality, VeilConfig.default.jpegQualityProbe)
    }
}
