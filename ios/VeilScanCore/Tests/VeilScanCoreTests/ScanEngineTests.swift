import Foundation
import XCTest

@testable import VeilScanCore

/// Whole scans against JSON recorded from the reference engine.
final class ScanEngineTests: XCTestCase {
    static let scans: [JSONValue] = try! ScanFixtures.json("scans.json").arrayValue!
    static let models = ReferenceNets.load(directory: Repo.url("checkpoints"))

    private func record(_ name: String) throws -> JSONValue {
        try XCTUnwrap(Self.scans.first { $0["name"]?.stringValue == name }, name)
    }

    private func options(_ c: JSONValue) -> ScanOptions {
        var o = ScanOptions()
        if let tier = c["tier"]?.stringValue { o.tier = tier }
        o.threshold = c["threshold"]?.doubleValue
        o.policy = c["policy"]!.stringValue!
        if let names = c["detectors"]?.stringValue {
            o.detectors = names.split(separator: ",").map(String.init)
        }
        if c["deep"]!.boolValue! { o.models = Self.models }
        if let size = c["tile_size"]?.intValue { o.config.tileSize = size }
        if let overlap = c["tile_overlap"]?.intValue { o.config.tileOverlap = overlap }
        return o
    }

    private func bytes(_ c: JSONValue) throws -> [UInt8] {
        let path = c["path"]!.stringValue!
        if path.hasPrefix("repo:") { return try Repo.bytes(String(path.dropFirst(5))) }
        return try ScanFixtures.bytes(String(path.dropFirst("fixture:".count)))
    }

    /// Compares two JSON trees. Strings, integers, flags and key order must be equal.
    /// Floats inside detector `extras` may differ by `extras` relative; other floats,
    /// which are rounded to 6 decimals, by `rounded` absolute.
    private func compare(
        _ got: JSONValue, _ want: JSONValue, _ path: String, rounded: Double, extras: Double, inExtras: Bool = false,
        problems: inout [String]
    ) {
        switch (got, want) {
        case (.object(let a), .object(let b)):
            if a.keys != b.keys {
                problems.append("\(path): keys \(a.keys) != \(b.keys)")
                return
            }
            // The checkpoint path is an absolute path on the machine that recorded it.
            for key in a.keys where key != "ckpt" {
                compare(
                    a[key]!, b[key]!, path + "." + key, rounded: rounded, extras: extras,
                    inExtras: inExtras || key == "extras", problems: &problems)
            }
        case (.array(let a), .array(let b)):
            if a.count != b.count {
                problems.append("\(path): count \(a.count) != \(b.count)")
                return
            }
            for i in 0..<a.count {
                var label = "[\(i)]"
                if let name = b[i]["detector"]?.stringValue { label = "[\(name)]" }
                compare(
                    a[i], b[i], path + label, rounded: rounded, extras: extras, inExtras: inExtras, problems: &problems)
            }
        case (.double(let a), .double(let b)):
            if a.isNaN && b.isNaN { return }
            let limit = inExtras ? extras * max(abs(a), abs(b), 1e-300) : rounded
            if abs(a - b) > limit { problems.append("\(path): \(a) != \(b)") }
        default:
            if got != want { problems.append("\(path): \(got.serialized(indent: nil)) != \(want.serialized(indent: nil))") }
        }
    }

    /// The reference numbers here were taken with OpenCV's own 8x8 DCT, which the Swift
    /// DCT reproduces bit for bit, so the rounded values must be identical.
    private func assertExact(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let c = try record(name)
        XCTAssertEqual(c["dct"]?.stringValue, "opencv")
        let result = try ScanEngine.analyze(data: try bytes(c), options: options(c))
        var problems: [String] = []
        compare(result.toJSON(), c["expect"]!, name, rounded: 0.0, extras: 1e-9, problems: &problems)
        XCTAssertEqual(problems, [], file: file, line: line)
    }

    // MARK: Specimen

    /// Every detector on the specimen, run once for all specimen tests. The detectors are
    /// independent, so the test spreads them over a few threads; fusing the results is
    /// then exactly what the engine does for an image that fits in one tile.
    static let specimen: (image: Raster, bytes: [UInt8], results: [DetectionResult]) = {
        final class Slots: @unchecked Sendable {
            let lock = NSLock()
            var next = 0
            var results: [DetectionResult?]
            init(_ n: Int) { results = [DetectionResult?](repeating: nil, count: n) }
        }
        let bytes = try! Repo.bytes("examples/specimen-hello.png")
        let image = try! ImageLoading.loadRGB(bytes)
        let detectors = DetectorRegistry.all(models: models)
        let slots = Slots(detectors.count)
        let context = AnalyzeContext()
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            while true {
                slots.lock.lock()
                let i = slots.next
                slots.next += 1
                slots.lock.unlock()
                if i >= detectors.count { return }
                let r = detectors[i].analyze(image, context: context).clamped()
                slots.lock.lock()
                slots.results[i] = r
                slots.lock.unlock()
            }
        }
        return (image, bytes, slots.results.map { $0! })
    }()

    private func fuseSpecimen(_ results: [DetectionResult]) -> EnsembleResult {
        let s = Self.specimen
        let fused = ScanEngine.fuseCalibrated(
            results, options: ScanOptions(), shape: [s.image.height, s.image.width, 3], rgb: s.image, sourceBytes: s.bytes)
        return ScanEngine.applyPresentPolicy(fused, "generator")
    }

    private var haveNetworks: Bool {
        Self.models.residualCNN != nil && Self.models.fsnetLite != nil
    }

    /// Without networks the two deep detectors skip.
    func testSpecimenWithoutNetworks() throws {
        let c = try record("specimen")
        XCTAssertEqual(c["dct"]?.stringValue, "opencv")
        let context = AnalyzeContext()
        let results: [DetectionResult] = Self.specimen.results.map { r in
            switch r.detector {
            case "residual_cnn": return ResidualCNNDetector().analyze(Self.specimen.image, context: context)
            case "fsnet_lite": return FSNetLiteDetector().analyze(Self.specimen.image, context: context)
            default: return r
            }
        }
        XCTAssertEqual(results.count, 24)
        let fused = fuseSpecimen(results)
        var problems: [String] = []
        compare(fused.toJSON(), c["expect"]!, "specimen", rounded: 0.0, extras: 1e-9, problems: &problems)
        XCTAssertEqual(problems, [])
        XCTAssertEqual(fused.imageShape, [540, 960, 3])
        XCTAssertEqual(fused.active, 19)
        XCTAssertEqual(fused.skipped, 5)
    }

    /// What the reference command line prints for the specimen with its networks. The
    /// stock reference build takes its 8x8 DCT from a vendor library that rounds the last
    /// bits differently, so values that depend on the DCT agree to about 1e-7 relative.
    func testSpecimenWithNetworksAgainstStockReference() throws {
        try XCTSkipIf(!haveNetworks, "no checkpoints in this checkout")
        let c = try record("specimen_reference_run")
        XCTAssertEqual(c["dct"]?.stringValue, "ipp")
        let fused = fuseSpecimen(Self.specimen.results)
        var problems: [String] = []
        compare(fused.toJSON(), c["expect"]!, "specimen", rounded: 1.000001e-6, extras: 1e-6, problems: &problems)
        XCTAssertEqual(problems, [])
        XCTAssertFalse(fused.present)
        XCTAssertEqual(fused.active, 21)
        XCTAssertEqual(fused.skipped, 3)
    }

    /// The engine entry point on the specimen, with a detector subset to keep it quick,
    /// gives the same per-detector results as the full run.
    func testSpecimenThroughTheEngine() throws {
        let names = ["dct", "dwt", "fourier_mellin"]
        let r = try ScanEngine.analyze(data: Self.specimen.bytes, options: ScanOptions(detectors: names))
        XCTAssertEqual(r.detectors.map { $0.detector }, names.sorted())
        for d in r.detectors {
            let full = try XCTUnwrap(Self.specimen.results.first { $0.detector == d.detector })
            XCTAssertEqual(d.toJSON(), full.toJSON(), d.detector)
        }
        XCTAssertEqual(r.threshold, 0.669729)
        XCTAssertEqual(r.imageShape, [540, 960, 3])
    }

    func testSmallCover() throws {
        try assertExact("cover_64")
    }

    func testAlphaImage() throws {
        try assertExact("rgba")
    }

    func testTinyImage() throws {
        try assertExact("tiny")
    }

    func testPaletteImage() throws {
        try assertExact("palette")
    }

    func testJPEGInput() throws {
        try assertExact("jpeg_q70")
        let c = try record("jpeg_q70")
        XCTAssertEqual(c["expect"]!["jpeg_container"], .bool(true))
        XCTAssertEqual(c["expect"]!["jpeg_quality_est"], .int(70))
    }

    func testDetectorSubset() throws {
        try assertExact("few_detectors")
    }

    func testCameraPolicyTierAndThreshold() throws {
        try assertExact("cover_64_camera")
        let c = try record("cover_64_camera")
        // The camera operating point decides and reports its own threshold.
        XCTAssertEqual(c["expect"]!["threshold"]?.doubleValue, OperatingPoint.camera.threshold)
        XCTAssertEqual(c["expect"]!["operating_point_id"]?.stringValue, OperatingPoint.camera.id)
        XCTAssertEqual(c["expect"]!["policy"]?.stringValue, "camera")
    }

    func testFastTierAndPolicySpelling() throws {
        try assertExact("cover_64_fast")
        XCTAssertEqual(try record("cover_64_fast")["expect"]!["policy"]?.stringValue, "both")
    }

    func testDeepDetectorsOn128() throws {
        try XCTSkipIf(!haveNetworks, "no checkpoints in this checkout")
        func scan(_ name: String) throws -> EnsembleResult {
            let c = try record(name)
            let result = try ScanEngine.analyze(data: try bytes(c), options: options(c))
            var problems: [String] = []
            compare(result.toJSON(), c["expect"]!, name, rounded: 0.0, extras: 1e-9, problems: &problems)
            XCTAssertEqual(problems, [])
            return result
        }
        let marked = try scan("marked_128_deep")
        let cover = try scan("cover_128_deep")
        // The frequency network separates the marked image from its cover; so does the DCT pair.
        func head(_ r: EnsembleResult, _ name: String) -> DetectionResult { r.detectors.first { $0.detector == name }! }
        func pair(_ r: EnsembleResult) -> Double { head(r, "dct").extras["pair_34_43"]!.doubleValue! }
        XCTAssertGreaterThan(head(marked, "fsnet_lite").score, head(cover, "fsnet_lite").score + 0.3)
        XCTAssertGreaterThan(head(marked, "dct").score, head(cover, "dct").score)
        XCTAssertGreaterThan(pair(marked), pair(cover))
        XCTAssertEqual(head(marked, "fsnet_lite").extras["n_windows"], .int(1))
        XCTAssertFalse(head(marked, "residual_cnn").skipped)
        XCTAssertEqual(marked.jpegDCTPair3443, pair(marked))
    }

    // MARK: Tiling

    private func tiledImage() -> Raster {
        var g = ScanLCG(17)
        let h = 120
        let w = 140
        var pixels = [UInt8](repeating: 0, count: h * w * 3)
        for y in 0..<h {
            for x in 0..<w {
                let base = (x * 3 + y * 2) % 256
                for c in 0..<3 {
                    pixels[(y * w + x) * 3 + c] = UInt8((base + c * 40 + Int(g.next() % 32)) % 256)
                }
            }
        }
        return Raster(width: w, height: h, channels: 3, pixels: pixels)
    }

    func testTiledRunTakesBestTile() throws {
        let c = try record("tiled_array")
        let image = tiledImage()
        var o = options(c)
        let result = ScanEngine.analyze(rgb: image, sourceBytes: nil, options: o)
        var problems: [String] = []
        compare(result.toJSON(), c["expect"]!, "tiled", rounded: 0.0, extras: 1e-9, problems: &problems)
        XCTAssertEqual(problems, [])
        let dct = try XCTUnwrap(result.detectors.first { $0.detector == "dct" })
        XCTAssertEqual(dct.extras["tile_max"]?.doubleValue, dct.score)
        XCTAssertLessThanOrEqual(dct.extras["tile_mean"]!.doubleValue!, dct.score)
        XCTAssertEqual(Array(dct.extras.keys.suffix(2)), ["tile_max", "tile_mean"])
        let heat = try XCTUnwrap(result.heatmap)
        XCTAssertEqual([heat.width, heat.height], [140, 120])

        // A coarser stitching grid changes the heatmap size and nothing else.
        o.heatmapLimit = 50
        o.detectors = ["dct", "srm"]
        let coarse = ScanEngine.analyze(rgb: image, sourceBytes: nil, options: o)
        XCTAssertEqual(coarse.detectors.count, 2)
        for d in coarse.detectors {
            let full = try XCTUnwrap(result.detectors.first { $0.detector == d.detector })
            XCTAssertEqual(d.toJSON(), full.toJSON(), d.detector)
        }
        XCTAssertEqual([coarse.heatmap?.width, coarse.heatmap?.height], [47, 40])
    }

    // MARK: Entry points

    func testHuntTargetsAreRefused() {
        let pdf = Array("%PDF-1.4\n1 0 obj\n<< >>\nendobj\n%%EOF\n".utf8)
        XCTAssertThrowsError(try ScanEngine.analyze(data: pdf)) { error in
            XCTAssertEqual("\(error)", "PDF is a hunt target, not an image scan. Use: veilscan hunt")
        }
        let zip: [UInt8] = [0x50, 0x4B, 0x03, 0x04] + [UInt8](repeating: 0, count: 40)
        XCTAssertThrowsError(try ScanEngine.analyze(data: zip)) { error in
            XCTAssertEqual("\(error)", "ZIP is a hunt target, not an image scan. Use: veilscan hunt")
        }
        XCTAssertThrowsError(try ScanEngine.analyze(data: Array("not an image".utf8)))
    }

    func testPixelsWithoutFileAreNotJPEGContainers() throws {
        let image = try ImageLoading.loadRGB(try ScanFixtures.bytes("images/cover_64.png"))
        let r = ScanEngine.analyze(rgb: image, sourceBytes: nil, options: ScanOptions(detectors: ["chi_square"]))
        XCTAssertFalse(r.jpegContainer)
        XCTAssertFalse(r.jpegLike)
        XCTAssertEqual(r.jpegFreqWeight, 0.0)
        XCTAssertNil(r.jpegDCTPair3443)
        XCTAssertEqual(r.detectors.count, 1)
        XCTAssertEqual(r.imageShape, [64, 64, 3])
        XCTAssertEqual(r.threshold, OperatingPoint.generator.threshold)
        XCTAssertEqual(r.operatingPointID, OperatingPoint.generator.id)
        XCTAssertEqual(r.camera?.threshold, OperatingPoint.camera.threshold)
    }

    func testJPEGPairIsStampedNextToTheTable() throws {
        let data = try ScanFixtures.bytes("q50_444.jpg")
        let r = try ScanEngine.analyze(data: data, options: ScanOptions(detectors: ["dct", "chi_square"]))
        let js = r.toJSON()
        XCTAssertEqual(js["jpeg_container"], .bool(true))
        XCTAssertEqual(js["jpeg_like"], .bool(true))
        XCTAssertEqual(js["jpeg_luma_q_34"], .int(51))
        XCTAssertEqual(js["jpeg_luma_q_43"], .int(56))
        XCTAssertEqual(js["jpeg_quality_est"], .int(50))
        XCTAssertEqual(js["jpeg_freq_weight"], .double(0.7))
        let dct = try XCTUnwrap(r.detectors.first { $0.detector == "dct" })
        let pair = try XCTUnwrap(js["jpeg_dct_pair_34_43"]?.doubleValue)
        XCTAssertGreaterThanOrEqual(pair, 0.0)
        XCTAssertEqual(pair, dct.extras["pair_34_43"]!.doubleValue!, accuracy: 1e-5)
        let only = try ScanEngine.analyze(data: data, options: ScanOptions(detectors: ["chi_square"]))
        XCTAssertEqual(only.toJSON()["jpeg_dct_pair_34_43"], .null)
    }

    func testLockedOperatingPointOverridesThreshold() throws {
        let data = try ScanFixtures.bytes("images/cover_64.png")
        let names = ["chi_square", "dct", "dwt"]
        let locked = try ScanEngine.analyze(data: data, options: ScanOptions(threshold: 0.01, detectors: names))
        XCTAssertEqual(locked.threshold, 0.669729)
        XCTAssertFalse(locked.present)

        var open = VeilConfig.default
        open.operatingPoint = nil
        let free = try ScanEngine.analyze(
            data: data, options: ScanOptions(threshold: 0.01, detectors: names, config: open))
        XCTAssertEqual(free.threshold, 0.01)
        XCTAssertTrue(free.present)
        XCTAssertNil(free.operatingPointID)
        XCTAssertEqual(free.score, locked.score)

        var plain = open
        plain.cameraOperatingPoint = nil
        let bare = try ScanEngine.analyze(data: data, options: ScanOptions(policy: "camera", detectors: names, config: plain))
        XCTAssertNil(bare.camera)
        XCTAssertEqual(bare.threshold, VeilConfig.default.threshold)
        XCTAssertEqual(bare.policy, "camera")
        XCTAssertNil(bare.toJSON()["camera"])
    }

    func testPresentPolicy() {
        var r = EnsembleResult(
            present: true, score: 0.7, confidence: 0.5, uncertainty: 0.1, threshold: 0.669729, explanation: "",
            detectors: [], imageShape: [1, 1, 3])
        r.camera = CameraVerdict(
            operatingPointID: "cam", status: "locked", threshold: 0.75553, present: false, fprEst: 0.05, n: 50)
        let generator = ScanEngine.applyPresentPolicy(r, "generator")
        XCTAssertTrue(generator.present)
        XCTAssertEqual(generator.policy, "generator")
        let camera = ScanEngine.applyPresentPolicy(r, " CAMERA ")
        XCTAssertFalse(camera.present)
        XCTAssertEqual(camera.threshold, 0.75553)
        XCTAssertEqual(camera.operatingPointID, "cam")
        XCTAssertEqual(camera.policy, "camera")
        let both = ScanEngine.applyPresentPolicy(r, "both")
        XCTAssertTrue(both.present)
        XCTAssertEqual(both.policy, "both")
        XCTAssertEqual(ScanEngine.applyPresentPolicy(r, "nonsense").policy, "generator")
        XCTAssertEqual(
            camera.toJSON()["camera"]?.objectValue?.keys,
            ["operating_point_id", "status", "threshold", "present", "fpr_est", "n"])
    }

    func testCancellationProgressAndUnknownTier() throws {
        let image = try ImageLoading.loadRGB(try ScanFixtures.bytes("images/tiny_24x31.png"))
        let stopped = ScanOptions(control: RunControl(isCancelled: { true }))
        XCTAssertThrowsError(try ScanEngine.run(rgb: image, sourceBytes: nil, options: stopped)) { error in
            XCTAssertEqual("\(error)", "cancelled")
        }
        let verdict = ScanEngine.analyze(rgb: image, sourceBytes: nil, options: stopped)
        XCTAssertFalse(verdict.present)
        XCTAssertEqual(verdict.explanation, "cancelled")
        XCTAssertEqual(verdict.detectors.count, 0)

        let unknown = ScanEngine.analyze(rgb: image, sourceBytes: nil, options: ScanOptions(tier: "quick"))
        XCTAssertEqual(unknown.explanation, "unknown tier quick")

        final class Log: @unchecked Sendable {
            let lock = NSLock()
            var stages: [String] = []
            var fractions: [Double] = []
        }
        let log = Log()
        let control = RunControl(progress: { stage, fraction in
            log.lock.lock()
            log.stages.append(stage)
            log.fractions.append(fraction ?? -1)
            log.lock.unlock()
        })
        let names = ["dwt", "chi_square", "dct"]
        _ = ScanEngine.analyze(rgb: image, sourceBytes: nil, options: ScanOptions(detectors: names, control: control))
        XCTAssertEqual(log.stages, ["chi_square", "dct", "dwt"])
        XCTAssertEqual(log.fractions, [0.0, 1.0 / 3.0, 2.0 / 3.0])
    }

    func testResultJSONShape() throws {
        let r = try ScanEngine.analyze(
            data: try ScanFixtures.bytes("images/tiny_24x31.png"), options: ScanOptions(detectors: ["dct"]))
        let js = try XCTUnwrap(r.toJSON().objectValue)
        XCTAssertEqual(
            js.keys,
            [
                "schema_version", "present", "score", "confidence", "uncertainty", "threshold", "family_hint",
                "lsb_score", "freq_score", "class_score", "operating_point_id", "jpeg_like", "jpeg_blockiness",
                "jpeg_container", "jpeg_quality_est", "jpeg_subsampling", "jpeg_freq_weight", "jpeg_luma_q_34",
                "jpeg_luma_q_43", "jpeg_dct_pair_34_43", "policy", "explanation", "active", "skipped", "image_shape",
                "has_heatmap", "detectors", "camera",
            ])
        XCTAssertEqual(
            js["detectors"]?.arrayValue?.first?.objectValue?.keys,
            ["detector", "score", "confidence", "explanation", "extras", "skipped", "tier", "has_heatmap"])
    }
}
