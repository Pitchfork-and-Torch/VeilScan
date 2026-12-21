import Foundation
import XCTest

@testable import VeilScanCore

/// Inputs for the numeric tests. The reference side ran the same generator, so only the
/// expected outputs are stored. Values are multiples of 1/8 and exact in both languages.
struct ScanLCG {
    var state: UInt64

    init(_ seed: Int) {
        state = UInt64(seed)
    }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 33
    }

    mutating func value() -> Double {
        (Double(next() % 2001) - 1000.0) / 8.0
    }

    mutating func values(_ n: Int) -> [Double] {
        (0..<n).map { _ in value() }
    }

    mutating func byte() -> UInt8 {
        UInt8(next() % 256)
    }
}

enum ScanFixtures {
    static let directory = "ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/scan/"

    static func json(_ name: String) throws -> JSONValue {
        try Repo.json(directory + name)
    }

    static func bytes(_ name: String) throws -> [UInt8] {
        try Repo.bytes(directory + name)
    }

    static func doubles(_ value: JSONValue?) -> [Double] {
        (value?.arrayValue ?? []).map { $0.doubleValue ?? .nan }
    }

    static func ints(_ value: JSONValue?) -> [Int] {
        (value?.arrayValue ?? []).map { $0.intValue ?? Int.min }
    }
}

/// FFT, SVD, least squares, the 8x8 DCT, tiling and alpha compositing against values
/// recorded from NumPy, OpenCV and Pillow.
final class ScanEngineNumericTests: XCTestCase {
    static let numeric: JSONValue = try! ScanFixtures.json("numeric.json")

    private func cases(_ key: String) -> [JSONValue] {
        Self.numeric[key]?.arrayValue ?? []
    }

    /// Largest difference, relative to the largest expected magnitude.
    private func worst(_ got: [Double], _ want: [Double]) -> Double {
        guard got.count == want.count else { return .infinity }
        let scale = max(want.map { abs($0) }.max() ?? 0.0, 1e-300)
        var d = 0.0
        for i in 0..<want.count { d = max(d, abs(got[i] - want[i]) / scale) }
        return d
    }

    func testFFTMatchesNumPy() {
        let list = cases("fft")
        XCTAssertEqual(list.count, 18)
        for c in list {
            let n = c["n"]!.intValue!
            var g = ScanLCG(c["seed"]!.intValue!)
            let re = g.values(n)
            let im = g.values(n)
            let out = FFT.fft(re: re, im: im)
            let wantRe = ScanFixtures.doubles(c["re"])
            let wantIm = ScanFixtures.doubles(c["im"])
            XCTAssertLessThan(worst(out.re + out.im, wantRe + wantIm), 1e-12, "fft n=\(n)")
        }
    }

    func testLargeFFTSampledBins() {
        let list = cases("fft_sampled")
        XCTAssertEqual(list.count, 10)
        for c in list {
            let n = c["n"]!.intValue!
            var g = ScanLCG(c["seed"]!.intValue!)
            let re = g.values(n)
            let im = g.values(n)
            let out = FFT.fft(re: re, im: im)
            let bins = ScanFixtures.ints(c["bins"])
            let got = bins.map { out.re[$0] } + bins.map { out.im[$0] }
            let want = ScanFixtures.doubles(c["re"]) + ScanFixtures.doubles(c["im"])
            XCTAssertLessThan(worst(got, want), 1e-12, "fft n=\(n)")
        }
    }

    func testRealFFT() {
        for c in cases("rfft") {
            let n = c["n"]!.intValue!
            var g = ScanLCG(c["seed"]!.intValue!)
            let out = FFT.rfft(g.values(n))
            XCTAssertEqual(out.re.count, n / 2 + 1)
            let want = ScanFixtures.doubles(c["re"]) + ScanFixtures.doubles(c["im"])
            XCTAssertLessThan(worst(out.re + out.im, want), 1e-12, "rfft n=\(n)")
        }
    }

    func testFFT2AndShiftedMagnitude() {
        let list = cases("fft2")
        XCTAssertEqual(list.count, 7)
        for c in list {
            let h = c["h"]!.intValue!
            let w = c["w"]!.intValue!
            var g = ScanLCG(c["seed"]!.intValue!)
            let x = g.values(h * w)
            let out = FFT.fft2(x, width: w, height: h)
            let want = ScanFixtures.doubles(c["re"]) + ScanFixtures.doubles(c["im"])
            XCTAssertLessThan(worst(out.re + out.im, want), 1e-12, "fft2 \(h)x\(w)")
            let mag = FFT.shiftedMagnitude2D(x, width: w, height: h)
            XCTAssertLessThan(worst(mag, ScanFixtures.doubles(c["shifted_mag"])), 1e-12, "shifted \(h)x\(w)")
        }
    }

    func testSpectrumHelpersOnLargerPlanes() {
        let list = cases("fft2_sampled")
        XCTAssertEqual(list.count, 5)
        for c in list {
            let h = c["h"]!.intValue!
            let w = c["w"]!.intValue!
            var g = ScanLCG(c["seed"]!.intValue!)
            let x = g.values(h * w)
            let index = ScanFixtures.ints(c["index"])
            let mag = FFT.shiftedMagnitude2D(x, width: w, height: h)
            XCTAssertLessThan(worst(index.map { mag[$0] }, ScanFixtures.doubles(c["mag"])), 1e-12, "mag \(h)x\(w)")

            // The mean is removed first, which leaves the center bin as rounding noise;
            // the sample there is compared on the scale of the largest one.
            let logMag = SpectralDSP.fftShiftMag(Plane(width: w, height: h, data: x))
            XCTAssertLessThan(
                worst(index.map { logMag.data[$0] }, ScanFixtures.doubles(c["log_mag"])), 1e-9, "log \(h)x\(w)")

            let profile = SpectralDSP.radialProfile(mag, width: w, height: h)
            XCTAssertEqual(profile.count, c["radial_size"]!.intValue!)
            let rings = ScanFixtures.ints(c["radial_index"])
            XCTAssertLessThan(
                worst(rings.map { profile[$0] }, ScanFixtures.doubles(c["radial"])), 1e-12, "radial \(h)x\(w)")
        }
    }

    func testSingularValues() {
        let list = cases("svd")
        XCTAssertEqual(list.count, 6)
        for c in list {
            let rows = c["rows"]!.intValue!
            let cols = c["cols"]!.intValue!
            var g = ScanLCG(c["seed"]!.intValue!)
            let a = g.values(rows * cols)
            let s = LinearAlgebra.singularValues(a, rows: rows, cols: cols)
            XCTAssertLessThan(worst(s, ScanFixtures.doubles(c["s"])), 1e-12, "svd \(rows)x\(cols)")

            // The right vectors reproduce the same values and are orthonormal.
            let (s2, vt) = LinearAlgebra.rightSingularVectors(a, rows: rows, cols: cols)
            XCTAssertLessThan(worst(s2, ScanFixtures.doubles(c["s"])), 1e-12)
            let k = s2.count
            XCTAssertEqual(vt.count, k * cols)
            for i in 0..<k {
                for j in i..<k {
                    var dot = 0.0
                    for t in 0..<cols { dot += vt[i * cols + t] * vt[j * cols + t] }
                    XCTAssertEqual(dot, i == j ? 1.0 : 0.0, accuracy: 1e-12)
                }
            }
            // |A v_i| equals s_i.
            for i in 0..<k {
                var norm = 0.0
                for r in 0..<rows {
                    var dot = 0.0
                    for t in 0..<cols { dot += a[r * cols + t] * vt[i * cols + t] }
                    norm += dot * dot
                }
                XCTAssertEqual(norm.squareRoot(), s2[i], accuracy: 1e-9 * max(s2[0], 1.0))
            }
        }
    }

    func testLeastSquares() {
        let list = cases("lstsq")
        XCTAssertEqual(list.count, 4)
        for c in list {
            let rows = c["rows"]!.intValue!
            let cols = c["cols"]!.intValue!
            var g = ScanLCG(c["seed"]!.intValue!)
            var a = g.values(rows * cols)
            for r in 0..<rows { a[r * cols + cols - 1] = 1.0 }
            let b = g.values(rows)
            let x = LinearAlgebra.leastSquares(a, rows: rows, cols: cols, b)
            XCTAssertLessThan(worst(x, ScanFixtures.doubles(c["x"])), 1e-11, "lstsq \(rows)x\(cols)")
        }
        // A rank-deficient system takes the minimum-norm solution, as NumPy does.
        let x = LinearAlgebra.leastSquares([1, 1, 1, 1, 1, 1], rows: 3, cols: 2, [2, 2, 2])
        XCTAssertEqual(x[0], 1.0, accuracy: 1e-12)
        XCTAssertEqual(x[1], 1.0, accuracy: 1e-12)
    }

    func testDCT8x8IsOpenCVsOwnEngineBitForBit() {
        let list = cases("dct8")
        XCTAssertEqual(list.count, 6)
        var ippGap: Float = 0
        for c in list {
            var g = ScanLCG(c["seed"]!.intValue!)
            var block = (0..<64).map { _ in Float(g.byte()) }
            if c["centered"]!.boolValue! { block = block.map { $0 - 127.5 } }
            let got = SpectralDSP.dct8x8(block)
            let plain = ScanFixtures.doubles(c["opencv"]).map { Float($0) }
            XCTAssertEqual(got, plain, "seed \(c["seed"]!.intValue!)")
            let ipp = ScanFixtures.doubles(c["ipp"]).map { Float($0) }
            let scale = ipp.map { abs($0) }.max()!
            for i in 0..<64 { ippGap = max(ippGap, abs(got[i] - ipp[i]) / scale) }
        }
        // An OpenCV build with IPP rounds differently in the last bits.
        XCTAssertLessThan(ippGap, 2e-6)
    }

    func testTiles() {
        let list = cases("tiles")
        XCTAssertEqual(list.count, 8)
        for c in list {
            let rects = ImageLoading.tiles(
                width: c["w"]!.intValue!, height: c["h"]!.intValue!, tile: c["tile"]!.intValue!,
                overlap: c["overlap"]!.intValue!)
            let want = c["rects"]!.arrayValue!.map { ScanFixtures.ints($0) }
            XCTAssertEqual(rects.map { [$0.y1, $0.x1, $0.y2, $0.x2] }, want, "\(c["h"]!.intValue!)x\(c["w"]!.intValue!)")
        }
    }

    func testAlphaCompositeMatchesPillowOnEveryAlpha() {
        // Every alpha against every value of three channel ramps: 65536 pixels.
        var pixels = [UInt8](repeating: 0, count: 256 * 256 * 4)
        for y in 0..<256 {
            for x in 0..<256 {
                let i = (y * 256 + x) * 4
                pixels[i] = UInt8(x)
                pixels[i + 1] = UInt8(255 - x)
                pixels[i + 2] = UInt8((x * 7 + 3) % 256)
                pixels[i + 3] = UInt8(y)
            }
        }
        let image = DecodedImage(format: "PNG", mode: "RGBA", width: 256, height: 256, channels: 4, pixels: pixels)
        let rgb = ImageLoading.rgb(from: image)
        XCTAssertEqual(rgb.channels, 3)
        let modulus: UInt64 = 2_305_843_009_213_693_951
        var acc: UInt64 = 0
        for v in rgb.pixels {
            let (high, low) = acc.multipliedFullWidth(by: 1_000_003)
            let (_, r) = modulus.dividingFullWidth((high, low))
            acc = (r + UInt64(v) + 1) % modulus
        }
        let paste = Self.numeric["paste"]!
        XCTAssertEqual(acc, UInt64(paste["hash"]!.intValue!))
        for s in paste["samples"]!.arrayValue! {
            let t = ScanFixtures.ints(s)
            XCTAssertEqual(Int(rgb.pixels[(t[1] * 256 + t[0]) * 3]), t[2], "value \(t[0]) alpha \(t[1])")
        }
    }

    func testLoaderModes() throws {
        // RGBA composites over white; a palette image converts without compositing.
        let rgba = try ImageLoading.loadRGB(try ScanFixtures.bytes("images/rgba_40x56.png"))
        XCTAssertEqual([rgba.width, rgba.height, rgba.channels], [56, 40, 3])
        var g = ScanLCG(13)
        var want = [UInt8]()
        for _ in 0..<(40 * 56) {
            let r = Int(g.byte())
            let gr = Int(g.byte())
            let b = Int(g.byte())
            let a = Int(g.byte())
            for c in [r, gr, b] {
                want.append(UInt8((c * a + 255 * (255 - a) + 127) / 255))
            }
        }
        XCTAssertEqual(rgba.pixels, want)
        let pal = try ImageLoading.loadRGB(try ScanFixtures.bytes("images/palette_90x70.png"))
        XCTAssertEqual([pal.width, pal.height, pal.channels], [70, 90, 3])
    }
}
