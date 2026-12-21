#if canImport(CoreML)
import CoreML
import XCTest

@testable import VeilScanCore

/// The committed Core ML packages against the pure-Swift reference networks,
/// which read the PyTorch checkpoints directly.
final class CoreMLParityTests: XCTestCase {
    private static let side = DeepModels.windowSize

    /// Windows cut from the specimen on a 128-pixel grid, plus flat and noisy ones.
    private func windows() throws -> [[Float]] {
        let side = Self.side
        var out: [[Float]] = []
        let image = try ImageCodec.decode(try Repo.bytes("examples/specimen-hello.png")).rgb()
        var y = 0
        while y + side <= image.height, out.count < 12 {
            var x = 0
            while x + side <= image.width, out.count < 12 {
                var window = [Float](repeating: 0, count: 3 * side * side)
                for c in 0..<3 {
                    for r in 0..<side {
                        for q in 0..<side {
                            window[c * side * side + r * side + q] =
                                Float(image.pixels[image.index(x + q, y + r, c)]) / 255
                        }
                    }
                }
                out.append(window)
                x += side
            }
            y += side
        }
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> UInt8 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: state >> 33)
        }
        for _ in 0..<4 {
            out.append((0..<3 * side * side).map { _ in Float(next()) / 255 })
        }
        out.append([Float](repeating: 0, count: 3 * side * side))
        out.append([Float](repeating: 1, count: 3 * side * side))
        return out
    }

    private func compare(package: String, reference: any DeepModelRunner) async throws {
        let model = try await CoreMLDeepModel.compiling(packageAt: Repo.url("ios/VeilScan/Models/\(package)"))
        let inputs = try windows()
        XCTAssertGreaterThanOrEqual(inputs.count, 6)
        let got = try model.logits(for: inputs)
        let want = try reference.logits(for: inputs)
        XCTAssertEqual(got.count, want.count)
        var worst: Float = 0
        for (a, b) in zip(got, want) {
            worst = max(worst, abs(a - b))
        }
        print("\(package): \(inputs.count) windows, largest logit difference \(worst)")
        XCTAssertLessThan(worst, 1e-3, "\(package) differs from the reference network")
    }

    func testResidualCNNPackageMatchesTheReferenceNetwork() async throws {
        let reference = try ReferenceNets.residualCNN(
            checkpoint: try Repo.bytes("checkpoints/" + ReferenceNets.residualCNNFile))
        try await compare(package: "ResidualCNN.mlpackage", reference: reference)
    }

    func testFSNetLitePackageMatchesTheReferenceNetwork() async throws {
        let reference = try ReferenceNets.fsnetLite(
            checkpoint: try Repo.bytes("checkpoints/" + ReferenceNets.fsnetLiteFile))
        try await compare(package: "FSNetLite.mlpackage", reference: reference)
    }
}
#endif
