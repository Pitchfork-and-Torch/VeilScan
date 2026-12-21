import Foundation

/// Window selection and tensor layout for the two small networks. Port of the input
/// side of `veilscan.detectors.deep`.
public enum DeepWindows {
    /// Square windows at native scale. Shrinking a larger image would wash out the marks
    /// the networks look for, so a larger image gives its four corners plus the center
    /// instead. An image smaller than the window on either side is resized to one window.
    public static func nativeWindows(_ image: Raster, size: Int = DeepModels.windowSize) -> [Raster] {
        let rgb = image.channels == 3 ? image : firstThreeChannels(image)
        let h = rgb.height
        let w = rgb.width
        if h < size || w < size { return [CVCompat.resizeArea(rgb, width: size, height: size)] }
        if h == size && w == size { return [rgb] }
        let coords = [
            (0, 0), (0, w - size), (h - size, 0), (h - size, w - size), ((h - size) / 2, (w - size) / 2),
        ]
        var out: [Raster] = []
        var seen: [(Int, Int)] = []
        for (y, x) in coords {
            if seen.contains(where: { $0.0 == y && $0.1 == x }) { continue }
            seen.append((y, x))
            out.append(rgb.cropped(x0: x, y0: y, x1: x + size, y1: y + size))
        }
        return out
    }

    private static func firstThreeChannels(_ image: Raster) -> Raster {
        let n = image.width * image.height
        var out = [UInt8](repeating: 0, count: n * 3)
        for i in 0..<n {
            for c in 0..<3 { out[i * 3 + c] = image.pixels[i * image.channels + c] }
        }
        return Raster(width: image.width, height: image.height, channels: 3, pixels: out)
    }

    /// One window as the networks take it: 0...1 floats, all of R, then G, then B.
    public static func planar(_ window: Raster) -> [Float] {
        let n = window.width * window.height
        var out = [Float](repeating: 0, count: 3 * n)
        window.pixels.withUnsafeBufferPointer { p in
            out.withUnsafeMutableBufferPointer { o in
                for i in 0..<n {
                    o[i] = Float(p[i * 3]) / 255.0
                    o[n + i] = Float(p[i * 3 + 1]) / 255.0
                    o[2 * n + i] = Float(p[i * 3 + 2]) / 255.0
                }
            }
        }
        return out
    }

    /// Mean over the windows of sigmoid(logit), in single precision as the reference
    /// computes it, and the window count.
    static func infer(_ runner: any DeepModelRunner, _ image: Raster) throws -> (p: Double, windows: Int) {
        let windows = nativeWindows(image)
        let logits = try runner.logits(for: windows.map(planar))
        var sum: Float = 0
        for z in logits { sum += 1 / (1 + exp(-z)) }
        return (Double(sum / Float(logits.count)), logits.count)
    }
}

/// What a deep detector needs besides the image: a loaded network, and where its
/// checkpoint came from, for the report.
struct DeepHead: Sendable {
    var runner: (any DeepModelRunner)?
    var file: String
    /// Directory the checkpoint was read from. Empty leaves the bare file name.
    var directory: String

    var path: String {
        if directory.isEmpty { return file }
        return directory.hasSuffix("/") ? directory + file : directory + "/" + file
    }

    func analyze(
        _ image: Raster, detector: any Detector, confidence: Double, label: String
    ) -> DetectionResult {
        guard let runner else {
            return detector.skip("no checkpoints/\(file) (train with scripts/train_lite.py)")
        }
        if image.channels < 3 { return detector.skip("crashed: ValueError: RGB required") }
        let p: Double
        let count: Int
        do {
            (p, count) = try DeepWindows.infer(runner, image)
        } catch {
            return detector.skip("crashed: \(error)")
        }
        var extras = JSONObject()
        extras["ckpt"] = .string(path)
        extras["n_windows"] = .int(count)
        let expl = "\(label) p=\(PyFormat.fixed(p, 3)) from \(file) windows=\(count)."
        return DetectionResult(
            detector: detector.name, score: p, confidence: confidence, explanation: expl, extras: extras,
            tier: detector.tier
        ).clamped()
    }
}

/// Port of `veilscan.detectors.deep.ResidualCNNDetector`. Skips without a network.
public struct ResidualCNNDetector: Detector {
    public let name = "residual_cnn"
    public let tier = "deep"
    let head: DeepHead

    /// - Parameter checkpointDirectory: where the checkpoint was read from, reported in `extras`.
    public init(runner: (any DeepModelRunner)? = nil, checkpointDirectory: String = "") {
        head = DeepHead(runner: runner, file: "residual_cnn.pt", directory: checkpointDirectory)
    }

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        head.analyze(image, detector: self, confidence: 0.7, label: "Residual CNN (YeNet/SRNet-lite)")
    }
}

/// Port of `veilscan.detectors.deep.FSNetLiteDetector`. Skips without a network.
public struct FSNetLiteDetector: Detector {
    public let name = "fsnet_lite"
    public let tier = "deep"
    let head: DeepHead

    /// - Parameter checkpointDirectory: where the checkpoint was read from, reported in `extras`.
    public init(runner: (any DeepModelRunner)? = nil, checkpointDirectory: String = "") {
        head = DeepHead(runner: runner, file: "fsnet_lite.pt", directory: checkpointDirectory)
    }

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        head.analyze(image, detector: self, confidence: 0.75, label: "FSNet-lite (ASPM+DMSA)")
    }
}
