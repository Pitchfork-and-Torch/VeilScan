import XCTest

@testable import VeilScanCore

/// Deterministic inputs shared by the spatial tests. The fixtures were produced from
/// the same generators, so inputs do not need to be stored.
enum ScanSpatialFixture {
    static let directory = "ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/scan-spatial/"

    static func load(_ name: String) throws -> JSONValue {
        try Repo.json(directory + name)
    }

    static func lcgBytes(seed: Int, count: Int) -> [UInt8] {
        var state = UInt64(seed)
        var out = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            state = (state &* 1_103_515_245 &+ 12345) & 0x7fff_ffff
            out[i] = UInt8((state >> 16) & 0xff)
        }
        return out
    }

    /// A float64 plane built from three generator bytes per sample. `gray` gives luma
    /// values of 8-bit pixels; `wide` gives signed values with a fractional part.
    static func plane(mode: String, width: Int, height: Int, seed: Int) -> Plane {
        let b = lcgBytes(seed: seed, count: width * height * 3)
        var data = [Double](repeating: 0, count: width * height)
        for i in 0..<data.count {
            let b0 = Double(b[3 * i])
            let b1 = Double(b[3 * i + 1])
            let b2 = Double(b[3 * i + 2])
            if mode == "gray" {
                data[i] = 0.299 * b0 + 0.587 * b1 + 0.114 * b2
            } else {
                data[i] = (b0 - 128.0) * 0.37 + b1 / 256.0 + b2 * 0.001
            }
        }
        return Plane(width: width, height: height, data: data)
    }

    static func image(kind: String, width w: Int, height h: Int, seed: Int) -> Raster {
        var px = [UInt8](repeating: 0, count: w * h * 3)
        switch kind {
        case "lcg":
            px = lcgBytes(seed: seed, count: w * h * 3)
        case "const":
            px = [UInt8](repeating: UInt8(seed), count: w * h * 3)
        default:
            let noise = kind == "lsb" ? lcgBytes(seed: seed, count: w * h) : []
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 3
                    switch kind {
                    case "formula":
                        px[i] = UInt8((x * x + 3 * y) % 256)
                        px[i + 1] = UInt8((x * y + 7) % 256)
                        px[i + 2] = UInt8((x ^ y) % 256)
                    case "smooth":
                        px[i] = UInt8(min(255, 3 * x + 2 * y))
                        px[i + 1] = UInt8(120 + (x * 5) % 17)
                        px[i + 2] = UInt8((y * 7 + x) % 256)
                    default:
                        let bit = Int(noise[y * w + x] & 1)
                        px[i] = UInt8((min(255, 2 * x + 3 * y) & 0xFE) | bit)
                        px[i + 1] = UInt8(((100 + x + (y * y) % 29) & 0xFE) | bit)
                        px[i + 2] = UInt8(((40 + (x * y) % 200) & 0xFE) | bit)
                    }
                }
            }
        }
        return Raster(width: w, height: h, channels: 3, pixels: px)
    }

    static func fnv(_ bytes: [UInt8]) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in bytes {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        return String(h, radix: 16)
    }

    static func littleEndian(_ v: UInt64) -> [UInt8] {
        (0..<8).map { UInt8((v >> (8 * UInt64($0))) & 0xff) }
    }

    static func doubles(_ v: JSONValue?) -> [Double] {
        (v?.arrayValue ?? []).map { $0.doubleValue ?? .nan }
    }

    static func ints(_ v: JSONValue?) -> [Int] {
        (v?.arrayValue ?? []).map { $0.intValue ?? -1 }
    }

    /// Relative closeness, with NaN equal to NaN.
    static func close(_ a: Double, _ b: Double, _ tolerance: Double) -> Bool {
        if a.isNaN || b.isNaN { return a.isNaN && b.isNaN }
        if a == b { return true }
        return abs(a - b) <= tolerance * max(1.0, abs(b))
    }

    static func assertClose(
        _ a: [Double], _ b: [Double], _ tolerance: Double, _ label: String, file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(a.count, b.count, label, file: file, line: line)
        guard a.count == b.count else { return }
        for i in 0..<a.count where !close(a[i], b[i], tolerance) {
            XCTFail("\(label): index \(i) got \(a[i]) want \(b[i])", file: file, line: line)
            return
        }
    }
}

final class ScanSpatialNumericTests: XCTestCase {
    private typealias F = ScanSpatialFixture

    func testChiSquareSurvivalMatchesSciPy() throws {
        let points = try F.load("numeric.json")["chi2"]?.arrayValue ?? []
        XCTAssertGreaterThan(points.count, 40)
        for p in points {
            let v = F.doubles(p)
            let got = Stats.chi2SF(v[0], df: v[1])
            let want = v[2]
            // Relative, so the far tail is held to the same standard as the body.
            XCTAssertLessThanOrEqual(abs(got - want), 1e-12 * want, "x=\(v[0]) df=\(v[1]) got \(got) want \(want)")
        }
        XCTAssertEqual(Stats.chi2SF(-1.0, df: 5), 1.0)
        XCTAssertEqual(Stats.chi2SF(0.0, df: 5), 1.0)
        XCTAssertEqual(Stats.chi2SF(.infinity, df: 5), 0.0)
        XCTAssertTrue(Stats.chi2SF(.nan, df: 5).isNaN)
    }

    func testRandomStreamsMatchNumPy() throws {
        let streams = try F.load("numeric.json")["rng"]?.arrayValue ?? []
        XCTAssertGreaterThan(streams.count, 8)
        for s in streams {
            let seed = UInt64(s["seed"]?.stringValue ?? "") ?? 0
            let n = s["n"]?.intValue ?? 0
            var rng = NumPyRandom(seed: seed)
            let raw = (0..<4).map { _ in String(rng.nextUInt64(), radix: 16) }
            XCTAssertEqual(raw, (s["raw"]?.arrayValue ?? []).map { $0.stringValue ?? "" }, "seed \(seed)")
            let perm = rng.permutation(n)
            XCTAssertEqual(
                F.fnv(perm.flatMap { F.littleEndian(UInt64($0)) }), s["perm_hash"]?.stringValue, "seed \(seed)")
            if let want = s["perm"] { XCTAssertEqual(perm, F.ints(want), "seed \(seed)") }
            let shuffled = rng.permutation((0..<n).map { Double($0) * 0.5 })
            XCTAssertEqual(
                F.fnv(shuffled.flatMap { F.littleEndian($0.bitPattern) }), s["shuffled_hash"]?.stringValue,
                "seed \(seed)")
            let draws = (0..<3).map { _ in Int(rng.integers(0, Int64(max(n, 1)))) }
            XCTAssertEqual(draws, F.ints(s["integers"]), "seed \(seed)")
            XCTAssertEqual(Int(rng.integers(-(1 << 40), 1 << 41)), s["big"]?.intValue, "seed \(seed)")
            XCTAssertEqual(rng.nextDouble(), s["uniform"]?.doubleValue, "seed \(seed)")
        }
    }

    func testOpenCVPrimitivesMatchRecordedOutputs() throws {
        let cases = try F.load("numeric.json")["cv"]?.arrayValue ?? []
        var seen = Set<String>()
        for c in cases {
            let op = c["op"]?.stringValue ?? ""
            seen.insert(op)
            let w = c["w"]?.intValue ?? 0
            let h = c["h"]?.intValue ?? 0
            let seed = c["seed"]?.intValue ?? 0
            let label = "\(op) \(w)x\(h) seed \(seed)"
            switch op {
            case "blur":
                let src = F.plane(mode: c["mode"]?.stringValue ?? "", width: w, height: h, seed: seed)
                let out = CVCompat.gaussianBlur(
                    src, ksize: c["ksize"]?.intValue ?? 0, sigma: c["sigma"]?.doubleValue ?? 0)
                F.assertClose(out.data, F.doubles(c["expect"]), 1e-12, label)
                XCTAssertEqual(out.data, F.doubles(c["expect"]), label)
            case "filter":
                let src = F.plane(mode: c["mode"]?.stringValue ?? "", width: w, height: h, seed: seed)
                let border: CVCompat.Border
                switch c["border"]?.stringValue {
                case "reflect": border = .reflect
                case "replicate": border = .replicate
                default: border = .reflect101
                }
                let out = CVCompat.filter2D(
                    src, kernel: F.doubles(c["kernel"]), kernelWidth: c["kw"]?.intValue ?? 0,
                    kernelHeight: c["kh"]?.intValue ?? 0, border: border)
                F.assertClose(out.data, F.doubles(c["expect"]), 1e-12, label)
                XCTAssertEqual(out.data, F.doubles(c["expect"]), label)
            case "kernel":
                let n = c["n"]?.intValue ?? 0
                let out = CVCompat.getGaussianKernel(n, sigma: c["sigma"]?.doubleValue ?? 0)
                XCTAssertEqual(out, F.doubles(c["expect"]), "kernel \(n)")
            case "hsv":
                var px = F.lcgBytes(seed: seed, count: w * h * 3)
                // First row gray, second row with blue equal to red, to reach every hue branch.
                for x in 0..<w {
                    px[x * 3 + 1] = px[x * 3]
                    px[x * 3 + 2] = px[x * 3]
                    px[(w + x) * 3 + 2] = px[(w + x) * 3]
                }
                let out = CVCompat.rgbToHSV8(Raster(width: w, height: h, channels: 3, pixels: px))
                XCTAssertEqual(out.pixels.map { Int($0) }, F.ints(c["expect"]), label)
            case "resize_f64":
                let src = F.plane(mode: c["mode"]?.stringValue ?? "", width: w, height: h, seed: seed)
                let out = CVCompat.resizeArea(src, width: c["dw"]?.intValue ?? 0, height: c["dh"]?.intValue ?? 0)
                F.assertClose(out.data, F.doubles(c["expect"]), 1e-12, label)
                XCTAssertEqual(out.data, F.doubles(c["expect"]), label)
            case "resize_u8":
                let cn = c["c"]?.intValue ?? 3
                let src = Raster(
                    width: w, height: h, channels: cn, pixels: F.lcgBytes(seed: seed, count: w * h * cn))
                let out = CVCompat.resizeArea(src, width: c["dw"]?.intValue ?? 0, height: c["dh"]?.intValue ?? 0)
                XCTAssertEqual(out.channels, cn)
                if let want = c["expect"] {
                    XCTAssertEqual(out.pixels.map { Int($0) }, F.ints(want), label)
                } else {
                    XCTAssertEqual(F.fnv(out.pixels), c["hash"]?.stringValue, label)
                }
            default:
                XCTFail("unknown case \(op)")
            }
        }
        XCTAssertEqual(seen, ["blur", "filter", "kernel", "hsv", "resize_f64", "resize_u8"])
    }

    func testBorderInterpolation() {
        XCTAssertEqual((-3...6).map { CVCompat.borderInterpolate($0, 4, .reflect101) }, [3, 2, 1, 0, 1, 2, 3, 2, 1, 0])
        XCTAssertEqual((-3...6).map { CVCompat.borderInterpolate($0, 4, .reflect) }, [2, 1, 0, 0, 1, 2, 3, 3, 2, 1])
        XCTAssertEqual((-3...6).map { CVCompat.borderInterpolate($0, 4, .replicate) }, [0, 0, 0, 0, 1, 2, 3, 3, 3, 3])
        XCTAssertEqual(CVCompat.borderInterpolate(-5, 1, .reflect101), 0)
    }

    func testNumPyReductionsAndBinning() throws {
        let cases = try F.load("numeric.json")["numpy"]?.arrayValue ?? []
        XCTAssertGreaterThan(cases.count, 4)
        for c in cases {
            let n = c["n"]?.intValue ?? 0
            let a = F.plane(mode: c["mode"]?.stringValue ?? "", width: n, height: 1, seed: c["seed"]?.intValue ?? 0)
                .data
            let label = "n=\(n)"
            XCTAssertEqual(NP.sum(a), c["sum"]?.doubleValue, label)
            XCTAssertEqual(NP.variance(a), c["var"]?.doubleValue, label)
            XCTAssertEqual(NP.median(a), c["median"]?.doubleValue, label)
            XCTAssertEqual(NP.percentile(a, 99), c["p99"]?.doubleValue, label)
            XCTAssertEqual(NP.percentile(a, 37.5), c["p37"]?.doubleValue, label)
            let hist = NP.histogram(a, bins: 16)
            XCTAssertEqual(hist.counts, F.ints(c["counts"]), label)
            XCTAssertEqual(hist.edges, F.doubles(c["edges"]), label)
            XCTAssertEqual(NP.density(counts: hist.counts, edges: hist.edges), F.doubles(c["density"]), label)
            XCTAssertEqual(NP.histogram(a, bins: 65, range: (-32, 32)).counts, F.ints(c["counts_range"]), label)
            for (key, got) in [
                ("entropy", DSP.entropy(a, bins: 16)), ("kurtosis", DSP.kurtosis(a)), ("skewness", DSP.skewness(a)),
                ("lap_nll", DSP.laplacianNegLogLike(a)),
            ] {
                let want = c[key]?.doubleValue ?? .nan
                XCTAssertTrue(F.close(got, want, 1e-12), "\(label) \(key) got \(got) want \(want)")
            }
        }
        XCTAssertEqual(NP.sum([Double]()), 0.0)
        XCTAssertTrue(NP.mean([Double]()).isNaN)
        XCTAssertTrue(NP.percentile([1.0, .nan, 3.0], 50).isNaN)
        XCTAssertEqual(NP.percentile(counts: [0, 3, 0, 1], 50), NP.percentile([1, 1, 1, 3], 50))
        XCTAssertEqual(NP.percentile(counts: [2, 5, 9, 1, 4], 99), NP.percentile([0, 0] + [Double](repeating: 1, count: 5)
            + [Double](repeating: 2, count: 9) + [3, 4, 4, 4, 4], 99))
    }
}
