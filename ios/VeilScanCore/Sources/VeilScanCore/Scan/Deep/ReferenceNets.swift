import Foundation

/// Pure-Swift Float32 forward passes of the two deep detectors, read straight from the
/// repository's PyTorch checkpoints. Ports of `veilscan.models.residual_cnn` and
/// `veilscan.models.fsnet` in eval mode.
public enum ReferenceNets {
    public static let residualCNNFile = "residual_cnn.pt"
    public static let fsnetLiteFile = "fsnet_lite.pt"

    /// Floats in one window: 3 planes of 128 x 128.
    public static let windowCount = 3 * DeepModels.windowSize * DeepModels.windowSize

    public struct InputError: Error, CustomStringConvertible, Sendable {
        public var message: String

        public var description: String { message }
    }

    public static func residualCNN(checkpoint: [UInt8]) throws -> any DeepModelRunner {
        try ResidualCNNReference(checkpoint: checkpoint)
    }

    public static func fsnetLite(checkpoint: [UInt8]) throws -> any DeepModelRunner {
        try FSNetLiteReference(checkpoint: checkpoint)
    }

    /// Both runners from a directory that holds `residual_cnn.pt` and `fsnet_lite.pt`.
    /// A missing file gives nil for that model, and so does a file that cannot be used.
    public static func load(directory: URL) -> DeepModels {
        var problems: [String] = []
        return load(directory: directory, problems: &problems)
    }

    /// As `load(directory:)`, and appends one line for every file that exists but cannot be used.
    public static func load(directory: URL, problems: inout [String]) -> DeepModels {
        var models = DeepModels()
        func bytes(_ name: String) -> [UInt8]? {
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            guard let data = try? Data(contentsOf: url) else {
                problems.append("\(name): cannot be read")
                return nil
            }
            return [UInt8](data)
        }
        if let file = bytes(residualCNNFile) {
            do {
                models.residualCNN = try ResidualCNNReference(checkpoint: file)
            } catch {
                problems.append("\(residualCNNFile): \(error)")
            }
        }
        if let file = bytes(fsnetLiteFile) {
            do {
                models.fsnetLite = try FSNetLiteReference(checkpoint: file)
            } catch {
                problems.append("\(fsnetLiteFile): \(error)")
            }
        }
        return models
    }

    static func check(_ windows: [[Float]]) throws {
        for (i, window) in windows.enumerated() where window.count != windowCount {
            throw InputError(message: "window \(i) has \(window.count) floats, expected \(windowCount)")
        }
    }
}

/// A named intermediate result of a forward pass, for comparing against another implementation.
public struct DeepStage: Sendable {
    public var name: String
    public var tensor: Tensor
}

/// The tensors of a checkpoint, checked against the names and shapes the module declares.
/// Mirrors a strict `load_state_dict`: a missing, extra, or misshapen tensor is an error.
struct CheckedStateDict {
    let tensors: [String: Tensor]

    init(checkpoint: [UInt8], expected: [(name: String, shape: [Int])]) throws {
        let found = try TorchCheckpoint.stateDict(checkpoint)
        for (name, shape) in expected {
            guard let tensor = found[name] else {
                throw TorchCheckpoint.Failure("checkpoint: tensor \(name) is missing")
            }
            if tensor.shape != shape {
                throw TorchCheckpoint.Failure(
                    "checkpoint: tensor \(name) has shape \(tensor.shape), expected \(shape)")
            }
        }
        let known = Set(expected.map { $0.name })
        if let extra = found.keys.sorted().first(where: { !known.contains($0) }) {
            throw TorchCheckpoint.Failure("checkpoint: unexpected tensor \(extra)")
        }
        tensors = found
    }

    subscript(_ name: String) -> Tensor {
        tensors[name]!
    }

    func affine(_ prefix: String) -> ChannelAffine {
        ChannelAffine(
            weight: self[prefix + ".weight"], bias: self[prefix + ".bias"],
            mean: self[prefix + ".running_mean"], variance: self[prefix + ".running_var"])
    }

    static func convolution(_ name: String, out: Int, in channels: Int, kernel: Int, bias: Bool = true)
        -> [(name: String, shape: [Int])]
    {
        var entries = [(name: name + ".weight", shape: [out, channels, kernel, kernel])]
        if bias { entries.append((name + ".bias", [out])) }
        return entries
    }

    static func batchNorm(_ name: String, channels: Int) -> [(name: String, shape: [Int])] {
        [
            (name + ".weight", [channels]), (name + ".bias", [channels]),
            (name + ".running_mean", [channels]), (name + ".running_var", [channels]),
            (name + ".num_batches_tracked", []),
        ]
    }
}

/// Collects named intermediate tensors during a forward pass.
private final class StageRecorder {
    var stages: [DeepStage] = []

    func callAsFunction(_ name: String, _ shape: [Int], _ values: UnsafePointer<Float>) {
        let data = Array(UnsafeBufferPointer(start: values, count: shape.reduce(1, *)))
        stages.append(DeepStage(name: name, tensor: Tensor(shape: shape, data: data)))
    }

    func finish(logit: Float) -> [DeepStage] {
        stages + [DeepStage(name: "logit", tensor: Tensor(shape: [1], data: [logit]))]
    }
}

private let side = DeepModels.windowSize
private let plane = side * side

// MARK: - ResidualCNN

/// `veilscan.models.residual_cnn.ResidualCNN` in eval mode.
public struct ResidualCNNReference: DeepModelRunner {
    private let hp: ConvLayer
    private let conv1: ConvLayer
    private let conv2: ConvLayer
    private let conv3: ConvLayer
    private let headWeight: [Float]
    private let headBias: Float

    public init(checkpoint: [UInt8]) throws {
        var expected = CheckedStateDict.convolution("hp", out: 16, in: 6, kernel: 5, bias: false)
        expected += CheckedStateDict.batchNorm("hp_bn", channels: 16)
        expected += CheckedStateDict.convolution("block.1", out: 32, in: 16, kernel: 3)
        expected += CheckedStateDict.batchNorm("block.2", channels: 32)
        expected += CheckedStateDict.convolution("block.5", out: 64, in: 32, kernel: 3)
        expected += CheckedStateDict.batchNorm("block.6", channels: 64)
        expected += CheckedStateDict.convolution("block.9", out: 96, in: 64, kernel: 3)
        expected += CheckedStateDict.batchNorm("block.10", channels: 96)
        expected += [("head.weight", [1, 192]), ("head.bias", [1])]
        let state = try CheckedStateDict(checkpoint: checkpoint, expected: expected)

        hp = ConvLayer(
            weight: state["hp.weight"], bias: nil, affine: state.affine("hp_bn"), stride: 1, padding: 2,
            inHeight: side, inWidth: side, negativeSlope: 0.1)
        conv1 = ConvLayer(
            weight: state["block.1.weight"], bias: state["block.1.bias"], affine: state.affine("block.2"),
            stride: 1, padding: 1, inHeight: side, inWidth: side, negativeSlope: 0.1)
        conv2 = ConvLayer(
            weight: state["block.5.weight"], bias: state["block.5.bias"], affine: state.affine("block.6"),
            stride: 1, padding: 1, inHeight: side / 2, inWidth: side / 2, negativeSlope: 0.1)
        conv3 = ConvLayer(
            weight: state["block.9.weight"], bias: state["block.9.bias"], affine: state.affine("block.10"),
            stride: 1, padding: 1, inHeight: side / 4, inWidth: side / 4, negativeSlope: 0.1)
        headWeight = state["head.weight"].data
        headBias = state["head.bias"].data[0]
    }

    private final class Workspace {
        let input: FloatBuffer
        let prepared: FloatBuffer
        let accumulator: FloatBuffer
        let mapA: FloatBuffer
        let mapB: FloatBuffer
        let features = FloatBuffer(count: 192)

        init(_ net: ResidualCNNReference) {
            let layers = [net.hp, net.conv1, net.conv2, net.conv3]
            input = FloatBuffer(count: 6 * plane)
            // One buffer per layer: each keeps its own zero border between windows.
            prepared = FloatBuffer(count: layers.reduce(0) { $0 + $1.preparedCount })
            accumulator = FloatBuffer(count: layers.map { $0.accumulatorCount }.max()!)
            mapA = FloatBuffer(count: layers.map { $0.outputCount }.max()!)
            mapB = FloatBuffer(count: layers.map { $0.outputCount }.max()!)
        }
    }

    private func forward(_ window: [Float], _ ws: Workspace, _ sink: StageRecorder?) -> Float {
        window.withUnsafeBufferPointer { source in
            ws.input.pointer.update(from: source.baseAddress!, count: 3 * plane)
        }
        DeepKernels.lsbPlane(ws.input.pointer, count: 3 * plane, into: ws.input.pointer + 3 * plane)
        sink?("input", [6, side, side], ws.input.pointer)

        var prepared = ws.prepared.pointer
        hp.prepare(input: ws.input.pointer, into: prepared)
        hp.run(prepared: prepared, accumulator: ws.accumulator.pointer, output: ws.mapA.pointer)
        sink?("hp", [16, side, side], ws.mapA.pointer)
        prepared += hp.preparedCount

        conv1.prepare(input: ws.mapA.pointer, into: prepared)
        conv1.run(prepared: prepared, accumulator: ws.accumulator.pointer, output: ws.mapB.pointer)
        sink?("block.3", [32, side, side], ws.mapB.pointer)
        prepared += conv1.preparedCount
        DeepKernels.averagePool2(ws.mapB.pointer, channels: 32, height: side, width: side, into: ws.mapA.pointer)

        conv2.prepare(input: ws.mapA.pointer, into: prepared)
        conv2.run(prepared: prepared, accumulator: ws.accumulator.pointer, output: ws.mapB.pointer)
        sink?("block.7", [64, side / 2, side / 2], ws.mapB.pointer)
        prepared += conv2.preparedCount
        DeepKernels.averagePool2(
            ws.mapB.pointer, channels: 64, height: side / 2, width: side / 2, into: ws.mapA.pointer)

        conv3.prepare(input: ws.mapA.pointer, into: prepared)
        conv3.run(prepared: prepared, accumulator: ws.accumulator.pointer, output: ws.mapB.pointer)
        sink?("block.11", [96, side / 4, side / 4], ws.mapB.pointer)

        DeepKernels.meanAndDeviation(
            ws.mapB.pointer, channels: 96, count: plane / 16, into: ws.features.pointer)
        sink?("features", [192], ws.features.pointer)
        return headWeight.withUnsafeBufferPointer {
            DeepKernels.dot($0.baseAddress!, ws.features.pointer, count: 192, bias: headBias)
        }
    }

    public func logits(for windows: [[Float]]) throws -> [Float] {
        try ReferenceNets.check(windows)
        if windows.isEmpty { return [] }
        let workspace = Workspace(self)
        return windows.map { forward($0, workspace, nil) }
    }

    /// Intermediate tensors for one window, ending with the logit.
    public func stages(for window: [Float]) throws -> [DeepStage] {
        try ReferenceNets.check([window])
        let workspace = Workspace(self)
        let recorder = StageRecorder()
        return recorder.finish(logit: forward(window, workspace, recorder))
    }
}

// MARK: - FSNetLite

/// `veilscan.models.fsnet.FSNetLite` in eval mode.
///
/// The FFT-based `dct2` and `idct2` of the ASPM block are linear maps of each 128 x 128 plane.
/// Because the window size is fixed they are applied as matrix products, `freq = A x A^T` and
/// `residual = B (freq * mask) B^T`, with `A = forwardMatrix(128)` and `B = inverseMatrix(128)`
/// derived from the same definition. `B` is not the inverse of `A`: the reference scales by the
/// real cosine factor instead of the complex phase, and that is reproduced here as written.
///
/// `mask` is `sigmoid(gate)`, resized once from 64 x 64 to 128 x 128 per channel with the
/// bilinear rule of `F.interpolate(..., align_corners=False)`.
public struct FSNetLiteReference: DeepModelRunner {
    private static let stemChannels = 9
    private static let gateSide = 64

    private let fuse: ConvLayer
    private let backbone0: ConvLayer
    private let backbone1: ConvLayer
    private let backbone2: ConvLayer
    /// Forward matrix A, its transpose, inverse matrix B, its transpose: 128 x 128 each.
    private let dct: [Float]
    private let dctTransposed: [Float]
    private let idct: [Float]
    private let idctTransposed: [Float]
    /// `sigmoid(gate)` resized to the window: 9 planes.
    private let mask: [Float]
    /// DMSA cosine bases: 8 planes of 16 x 16.
    private let basis: [Float]
    private let basisCount: Int
    private let squeezeWeight: [Float]
    private let squeezeBias: [Float]
    private let exciteWeight: [Float]
    private let exciteBias: [Float]
    private let headWeight: [Float]
    private let headBias: Float

    /// Row-major `n x n` matrix of the forward transform `_dct_1d`:
    /// `A[k][j] = 2 cos(pi k / 2n) * (cos(pi k j / n) + cos(pi k (j + 1) / n))`.
    ///
    /// The reference mirrors the input to length 2n, takes the real part of its FFT, and scales
    /// bin k by `2 cos(pi k / 2n)`. The real part of bin k of the mirrored signal is
    /// `sum_j x[j] (cos(pi k j / n) + cos(pi k (j + 1) / n))`.
    public static func forwardMatrix(_ n: Int) -> [Float] {
        var matrix = [Float](repeating: 0, count: n * n)
        for k in 0..<n {
            let scale = 2 * cos(Double.pi * Double(k) / Double(2 * n))
            for j in 0..<n {
                let a = cos(Double.pi * Double(k * j % (2 * n)) / Double(n))
                let b = cos(Double.pi * Double(k * (j + 1) % (2 * n)) / Double(n))
                matrix[k * n + j] = Float(scale * (a + b))
            }
        }
        return matrix
    }

    /// Row-major `n x n` matrix of one axis of `idct2`:
    /// `B[m][k] = (cos(pi k m / n) + cos(pi (k + 1) m / n)) / (2n * 2 cos(pi k / 2n))`.
    ///
    /// The reference divides bin k by `2 cos(pi k / 2n)` (never below the 1e-6 clamp for k < n),
    /// mirrors to length 2n, and takes the real part of the inverse FFT, which carries the 1/2n.
    public static func inverseMatrix(_ n: Int) -> [Float] {
        var matrix = [Float](repeating: 0, count: n * n)
        for m in 0..<n {
            for k in 0..<n {
                let scale = max(2 * cos(Double.pi * Double(k) / Double(2 * n)), 1e-6)
                let a = cos(Double.pi * Double(k * m % (2 * n)) / Double(n))
                let b = cos(Double.pi * Double((k + 1) * m % (2 * n)) / Double(n))
                matrix[m * n + k] = Float((a + b) / (Double(2 * n) * scale))
            }
        }
        return matrix
    }

    static func transposed(_ matrix: [Float], _ n: Int) -> [Float] {
        var out = [Float](repeating: 0, count: n * n)
        for r in 0..<n {
            for c in 0..<n {
                out[c * n + r] = matrix[r * n + c]
            }
        }
        return out
    }

    public init(checkpoint: [UInt8]) throws {
        let channels = Self.stemChannels
        let gateSide = Self.gateSide
        var expected: [(name: String, shape: [Int])] = [("aspm.gate", [1, channels, gateSide, gateSide])]
        expected += CheckedStateDict.convolution("aspm.fuse", out: 32, in: 3 * channels, kernel: 3)
        expected += CheckedStateDict.batchNorm("aspm.fuse_bn", channels: 32)
        expected += CheckedStateDict.convolution("backbone.0", out: 64, in: 32, kernel: 3)
        expected += CheckedStateDict.batchNorm("backbone.1", channels: 64)
        expected += CheckedStateDict.convolution("backbone.3", out: 96, in: 64, kernel: 3)
        expected += CheckedStateDict.batchNorm("backbone.4", channels: 96)
        expected += CheckedStateDict.convolution("backbone.6", out: 128, in: 96, kernel: 3)
        expected += CheckedStateDict.batchNorm("backbone.7", channels: 128)
        expected += [
            ("dmsa.uv", [8, 2]),
            ("dmsa.mlp.0.weight", [32, 128]), ("dmsa.mlp.0.bias", [32]),
            ("dmsa.mlp.2.weight", [128, 32]), ("dmsa.mlp.2.bias", [128]),
            ("head.weight", [1, 256]), ("head.bias", [1]),
        ]
        let state = try CheckedStateDict(checkpoint: checkpoint, expected: expected)

        fuse = ConvLayer(
            weight: state["aspm.fuse.weight"], bias: state["aspm.fuse.bias"], affine: state.affine("aspm.fuse_bn"),
            stride: 1, padding: 1, inHeight: side, inWidth: side, negativeSlope: 0.1)
        backbone0 = ConvLayer(
            weight: state["backbone.0.weight"], bias: state["backbone.0.bias"], affine: state.affine("backbone.1"),
            stride: 2, padding: 1, inHeight: side, inWidth: side, negativeSlope: 0.1)
        backbone1 = ConvLayer(
            weight: state["backbone.3.weight"], bias: state["backbone.3.bias"], affine: state.affine("backbone.4"),
            stride: 2, padding: 1, inHeight: side / 2, inWidth: side / 2, negativeSlope: 0.1)
        backbone2 = ConvLayer(
            weight: state["backbone.6.weight"], bias: state["backbone.6.bias"], affine: state.affine("backbone.7"),
            stride: 2, padding: 1, inHeight: side / 4, inWidth: side / 4, negativeSlope: 0.1)

        dct = Self.forwardMatrix(side)
        dctTransposed = Self.transposed(dct, side)
        idct = Self.inverseMatrix(side)
        idctTransposed = Self.transposed(idct, side)

        let gate = state["aspm.gate"].data
        var mask: [Float] = []
        mask.reserveCapacity(channels * plane)
        for c in 0..<channels {
            let open = gate[c * gateSide * gateSide..<(c + 1) * gateSide * gateSide].map(DeepKernels.sigmoid)
            mask += DeepKernels.bilinearResize(open, height: gateSide, width: gateSide, outHeight: side, outWidth: side)
        }
        self.mask = mask

        // cos(pi * y / h * (u + 0.5)) * cos(pi * x / w * (v + 0.5)) on the 16 x 16 map that
        // reaches the block, evaluated in Float32 in the order the reference writes it.
        let mapSide = side / 8
        let uv = state["dmsa.uv"]
        var basis: [Float] = []
        for i in 0..<uv.shape[0] {
            let u = uv.data[2 * i]
            let v = uv.data[2 * i + 1]
            for y in 0..<mapSide {
                let cy = cos(Float.pi * Float(y) / Float(mapSide) * (u + 0.5))
                for x in 0..<mapSide {
                    basis.append(cy * cos(Float.pi * Float(x) / Float(mapSide) * (v + 0.5)))
                }
            }
        }
        self.basis = basis
        basisCount = uv.shape[0]
        squeezeWeight = state["dmsa.mlp.0.weight"].data
        squeezeBias = state["dmsa.mlp.0.bias"].data
        exciteWeight = state["dmsa.mlp.2.weight"].data
        exciteBias = state["dmsa.mlp.2.bias"].data
        headWeight = state["head.weight"].data
        headBias = state["head.bias"].data[0]
    }

    private final class Workspace {
        /// Input of the fuse convolution: stem (9), residual (9), max-pooled residual (9).
        let fused: FloatBuffer
        let padded = FloatBuffer(count: (side + 4) * (side + 4))
        let planeA = FloatBuffer(count: plane)
        let planeB = FloatBuffer(count: plane)
        let prepared: FloatBuffer
        let accumulator: FloatBuffer
        let mapA: FloatBuffer
        let mapB: FloatBuffer
        let descriptor = FloatBuffer(count: 128)
        let hidden = FloatBuffer(count: 32)
        let features = FloatBuffer(count: 256)

        init(_ net: FSNetLiteReference) {
            let layers = [net.fuse, net.backbone0, net.backbone1, net.backbone2]
            fused = FloatBuffer(count: 3 * FSNetLiteReference.stemChannels * plane)
            prepared = FloatBuffer(count: layers.reduce(0) { $0 + $1.preparedCount })
            accumulator = FloatBuffer(count: layers.map { $0.accumulatorCount }.max()!)
            mapA = FloatBuffer(count: layers.map { $0.outputCount }.max()!)
            mapB = FloatBuffer(count: layers.map { $0.outputCount }.max()!)
        }
    }

    /// `stem_channels`: RGB, LSB planes, and `(x - avg_pool2d(x, 5, 1, 2)) * 16`.
    private func stem(_ window: [Float], _ ws: Workspace) {
        let out = ws.fused.pointer
        window.withUnsafeBufferPointer { source in
            out.update(from: source.baseAddress!, count: 3 * plane)
        }
        DeepKernels.lsbPlane(out, count: 3 * plane, into: out + 3 * plane)
        let padded = ws.padded.pointer
        let blur = ws.planeA.pointer
        for c in 0..<3 {
            let x = UnsafePointer(out) + c * plane
            for y in 0..<side {
                (padded + (y + 2) * (side + 4) + 2).update(from: x + y * side, count: side)
            }
            DeepKernels.boxMean5(padded: padded, height: side, width: side, into: blur)
            let target = out + (6 + c) * plane
            for i in 0..<plane {
                target[i] = (x[i] - blur[i]) * 16
            }
        }
    }

    /// ASPM up to the fuse convolution: fills the residual and max-pooled planes.
    private func spectralResidual(_ ws: Workspace, _ sink: StageRecorder?) {
        let channels = Self.stemChannels
        let fused = ws.fused.pointer
        let a = ws.planeA.pointer
        let b = ws.planeB.pointer
        dct.withUnsafeBufferPointer { forward in
            dctTransposed.withUnsafeBufferPointer { forwardT in
                idct.withUnsafeBufferPointer { inverse in
                    idctTransposed.withUnsafeBufferPointer { inverseT in
                        mask.withUnsafeBufferPointer { mask in
                            for c in 0..<channels {
                                let x = UnsafePointer(fused) + c * plane
                                let residual = fused + (channels + c) * plane
                                DeepKernels.multiplySquare(forward.baseAddress!, x, size: side, into: a)
                                DeepKernels.multiplySquare(a, forwardT.baseAddress!, size: side, into: b)
                                sink?("freq.\(c)", [side, side], b)
                                let gate = mask.baseAddress! + c * plane
                                for i in 0..<plane {
                                    b[i] *= gate[i]
                                }
                                DeepKernels.multiplySquare(inverse.baseAddress!, b, size: side, into: a)
                                DeepKernels.multiplySquare(a, inverseT.baseAddress!, size: side, into: residual)
                                DeepKernels.maxPool3(
                                    residual, height: side, width: side, scratch: a,
                                    into: fused + (2 * channels + c) * plane)
                            }
                        }
                    }
                }
            }
        }
    }

    /// DMSA: channel weights from cosine-projected statistics, applied in place.
    private func attention(_ map: UnsafeMutablePointer<Float>, _ ws: Workspace) {
        let channels = 128
        let count = plane / 64
        let descriptor = ws.descriptor.pointer
        let hidden = ws.hidden.pointer
        basis.withUnsafeBufferPointer { basis in
            for c in 0..<channels {
                let z = UnsafePointer(map) + c * count
                var total = 0.0
                for i in 0..<basisCount {
                    let wave = basis.baseAddress! + i * count
                    var sum = 0.0
                    var high = -Float.infinity
                    var low = Float.infinity
                    for p in 0..<count {
                        let v = z[p] * wave[p]
                        sum += Double(v)
                        high = max(high, v)
                        low = min(low, v)
                    }
                    total += Double((Float(sum / Double(count)) + high + low) / 3)
                }
                descriptor[c] = Float(total / Double(basisCount))
            }
        }
        squeezeWeight.withUnsafeBufferPointer { weight in
            for j in 0..<32 {
                let v = DeepKernels.dot(
                    weight.baseAddress! + j * channels, descriptor, count: channels, bias: squeezeBias[j])
                hidden[j] = v > 0 ? v : v * 0.1
            }
        }
        exciteWeight.withUnsafeBufferPointer { weight in
            for c in 0..<channels {
                let gain = DeepKernels.sigmoid(
                    DeepKernels.dot(weight.baseAddress! + c * 32, hidden, count: 32, bias: exciteBias[c]))
                let z = map + c * count
                for p in 0..<count {
                    z[p] *= gain
                }
            }
        }
    }

    private func forward(_ window: [Float], _ ws: Workspace, _ sink: StageRecorder?) -> Float {
        let channels = Self.stemChannels
        stem(window, ws)
        sink?("stem", [channels, side, side], ws.fused.pointer)
        if let sink {
            mask.withUnsafeBufferPointer { sink("mask", [channels, side, side], $0.baseAddress!) }
        }
        spectralResidual(ws, sink)
        sink?("residual", [channels, side, side], ws.fused.pointer + channels * plane)
        sink?("residual_max", [channels, side, side], ws.fused.pointer + 2 * channels * plane)

        var prepared = ws.prepared.pointer
        fuse.prepare(input: ws.fused.pointer, into: prepared)
        fuse.run(prepared: prepared, accumulator: ws.accumulator.pointer, output: ws.mapA.pointer)
        sink?("aspm", [32, side, side], ws.mapA.pointer)
        prepared += fuse.preparedCount

        backbone0.prepare(input: ws.mapA.pointer, into: prepared)
        backbone0.run(prepared: prepared, accumulator: ws.accumulator.pointer, output: ws.mapB.pointer)
        sink?("backbone.2", [64, side / 2, side / 2], ws.mapB.pointer)
        prepared += backbone0.preparedCount

        backbone1.prepare(input: ws.mapB.pointer, into: prepared)
        backbone1.run(prepared: prepared, accumulator: ws.accumulator.pointer, output: ws.mapA.pointer)
        sink?("backbone.5", [96, side / 4, side / 4], ws.mapA.pointer)
        prepared += backbone1.preparedCount

        backbone2.prepare(input: ws.mapA.pointer, into: prepared)
        backbone2.run(prepared: prepared, accumulator: ws.accumulator.pointer, output: ws.mapB.pointer)
        sink?("backbone.8", [128, side / 8, side / 8], ws.mapB.pointer)

        attention(ws.mapB.pointer, ws)
        sink?("dmsa", [128, side / 8, side / 8], ws.mapB.pointer)

        DeepKernels.meanAndDeviation(
            ws.mapB.pointer, channels: 128, count: plane / 64, into: ws.features.pointer)
        sink?("features", [256], ws.features.pointer)
        return headWeight.withUnsafeBufferPointer {
            DeepKernels.dot($0.baseAddress!, ws.features.pointer, count: 256, bias: headBias)
        }
    }

    public func logits(for windows: [[Float]]) throws -> [Float] {
        try ReferenceNets.check(windows)
        if windows.isEmpty { return [] }
        let workspace = Workspace(self)
        return windows.map { forward($0, workspace, nil) }
    }

    /// Intermediate tensors for one window, ending with the logit.
    public func stages(for window: [Float]) throws -> [DeepStage] {
        try ReferenceNets.check([window])
        let workspace = Workspace(self)
        let recorder = StageRecorder()
        return recorder.finish(logit: forward(window, workspace, recorder))
    }
}
