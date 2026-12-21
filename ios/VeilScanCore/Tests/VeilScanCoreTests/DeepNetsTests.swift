import Foundation
import XCTest

@testable import VeilScanCore

/// The reference values in `Fixtures/deep` were recorded from PyTorch running the reference
/// modules with the repository checkpoints.
final class DeepNetsTests: XCTestCase {
    static let fixtures = "ios/VeilScanCore/Tests/VeilScanCoreTests/Fixtures/deep/"

    static let reference: JSONValue = try! Repo.json(fixtures + "reference.json")

    private func floats(_ value: JSONValue?) -> [Float] {
        (value?.arrayValue ?? []).map { Float($0.doubleValue!) }
    }

    private func floatBytes(_ values: [Float]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(values.count * 4)
        for v in values {
            let bits = v.bitPattern
            out.append(UInt8(truncatingIfNeeded: bits))
            out.append(UInt8(truncatingIfNeeded: bits >> 8))
            out.append(UInt8(truncatingIfNeeded: bits >> 16))
            out.append(UInt8(truncatingIfNeeded: bits >> 24))
        }
        return out
    }

    private func assertClose(
        _ got: [Float], _ want: [Float], tolerance: Float, _ label: String, file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(got.count, want.count, label, file: file, line: line)
        for (i, (a, b)) in zip(got, want).enumerated() where !(abs(a - b) <= tolerance * max(1, abs(b))) {
            XCTFail("\(label)[\(i)]: \(a) is not \(b)", file: file, line: line)
            return
        }
    }

    // MARK: - Checkpoint reader

    func testCheckpointTensorsMatchPyTorch() throws {
        let manifest = try Repo.json("checkpoints/manifest.json")
        for model in manifest["models"]?.arrayValue ?? [] {
            let name = model["name"]!.stringValue!
            let file = try Repo.bytes("checkpoints/" + model["file"]!.stringValue!)
            XCTAssertEqual(SHA256.hex(file), model["sha256"]!.stringValue!, name)

            let checkpoint = try TorchCheckpoint(file)
            let expected = Self.reference["checkpoints"]![name]!.arrayValue!
            XCTAssertEqual(checkpoint.names, expected.map { $0["name"]!.stringValue! }, name)
            for row in expected {
                let key = row["name"]!.stringValue!
                let tensor = try XCTUnwrap(checkpoint.tensors[key], key)
                XCTAssertEqual(tensor.shape, row["shape"]!.arrayValue!.map { $0.intValue! }, key)
                XCTAssertEqual(tensor.data.first, Float(row["first"]!.doubleValue!), key)
                XCTAssertEqual(tensor.data.last, Float(row["last"]!.doubleValue!), key)
                XCTAssertEqual(SHA256.hex(floatBytes(tensor.data)), row["sha256"]!.stringValue!, key)
            }
        }
        XCTAssertEqual(manifest["models"]?.arrayValue?.count, 2)
    }

    func testCheckpointHonorsOffsetsStridesAndIntegerStorages() throws {
        let checkpoint = try TorchCheckpoint(try Repo.bytes(Self.fixtures + "views.pt"))
        let expected = try Repo.json(Self.fixtures + "views.json").objectValue!
        XCTAssertEqual(checkpoint.names, expected.keys)
        for (name, row) in expected.pairs {
            let tensor = try XCTUnwrap(checkpoint.tensors[name], name)
            XCTAssertEqual(tensor.shape, row["shape"]!.arrayValue!.map { $0.intValue! }, name)
            XCTAssertEqual(tensor.data, floats(row["data"]), name)
        }
        XCTAssertEqual(checkpoint.tensors["transposed"]?[5, 3], 11.5)
        XCTAssertEqual(checkpoint.tensors["counts"]?.data, [1, -2, 3_000_000_000])
    }

    // A state_dict pickle assembled by hand, wrapped in a stored zip.
    private enum Pickle {
        static func global(_ module: String, _ name: String) -> [UInt8] {
            var out: [UInt8] = [0x63]
            out += Array(module.utf8)
            out.append(0x0A)
            out += Array(name.utf8)
            out.append(0x0A)
            return out
        }

        static func string(_ text: String) -> [UInt8] {
            let n = text.utf8.count
            var out: [UInt8] = [0x58, UInt8(n & 255), UInt8(n >> 8 & 255), 0, 0]
            out += Array(text.utf8)
            return out
        }

        static func int(_ value: Int) -> [UInt8] {
            [0x4B, UInt8(value)]
        }

        static func tensor(
            storage: String = "FloatStorage", key: String = "0", count: Int = 6, offset: Int = 0,
            shape: [Int] = [2, 3], strides: [Int] = [3, 1], callable: [UInt8]? = nil
        ) -> [UInt8] {
            var out: [UInt8] = callable ?? global("torch._utils", "_rebuild_tensor_v2")
            // MARK, then the persistent id tuple: MARK ... TUPLE BINPERSID.
            out += [0x28, 0x28] as [UInt8]
            out += string("storage")
            out += global("torch", storage)
            out += string(key)
            out += string("cpu")
            out += int(count)
            out += [0x74, 0x51] as [UInt8]
            out += int(offset)
            out.append(0x28)
            for n in shape { out += int(n) }
            out += [0x74, 0x28] as [UInt8]
            for n in strides { out += int(n) }
            // TUPLE, NEWFALSE, an empty OrderedDict of hooks, TUPLE, REDUCE.
            out += [0x74, 0x89] as [UInt8]
            out += global("collections", "OrderedDict")
            out += [0x29, 0x52, 0x74, 0x52] as [UInt8]
            return out
        }

        static func stateDict(_ entries: [(String, [UInt8])]) -> [UInt8] {
            var out: [UInt8] = [0x80, 0x02]
            out += global("collections", "OrderedDict")
            out += [0x29, 0x52, 0x28] as [UInt8]
            for (name, value) in entries {
                out += string(name)
                out += value
            }
            out += [0x75, 0x2E] as [UInt8]
            return out
        }
    }

    private func storedZip(_ members: [(name: String, data: [UInt8])], method: Int = 0, damageCRC: Bool = false)
        -> [UInt8]
    {
        func put(_ target: inout [UInt8], _ fields: [(value: Int, width: Int)]) {
            for field in fields {
                for shift in 0..<field.width {
                    target.append(UInt8(truncatingIfNeeded: field.value >> (8 * shift)))
                }
            }
        }
        var out: [UInt8] = []
        var directory: [UInt8] = []
        for member in members {
            let name = Array(member.name.utf8)
            let crc = Int(CRC32.checksum(member.data)) ^ (damageCRC ? 1 : 0)
            let size = member.data.count
            let offset = out.count
            // Signature, version, flags, method, time and date, then CRC and sizes left at zero
            // as in the files torch writes, name length, extra length.
            put(&out, [(0x0403_4B50, 4), (0, 2), (0x0808, 2), (method, 2), (0, 4), (0, 4), (0, 4), (0, 4)])
            put(&out, [(name.count, 2), (3, 2)])
            out += name
            out += [0x46, 0x42, 0x00] as [UInt8]
            out += member.data
            put(&directory, [(0x0201_4B50, 4), (0, 2), (0, 2), (0x0808, 2), (method, 2), (0, 4)])
            put(&directory, [(crc, 4), (size, 4), (size, 4), (name.count, 2), (0, 2), (0, 2), (0, 2), (0, 2), (0, 4)])
            put(&directory, [(offset, 4)])
            directory += name
        }
        let start = out.count
        out += directory
        put(&out, [(0x0605_4B50, 4), (0, 2), (0, 2), (members.count, 2), (members.count, 2)])
        put(&out, [(directory.count, 4), (start, 4), (0, 2)])
        return out
    }

    private func checkpointFile(pickle: [UInt8], storage: [Float] = [1, 2, 3, 4, 5, 6]) -> [UInt8] {
        storedZip([
            ("archive/data.pkl", pickle), ("archive/byteorder", Array("little".utf8)),
            ("archive/data/0", floatBytes(storage)),
        ])
    }

    func testHandBuiltCheckpointParses() throws {
        let pickle = Pickle.stateDict([
            ("w", Pickle.tensor()), ("t", Pickle.tensor(shape: [3, 2], strides: [1, 3])),
        ])
        let tensors = try TorchCheckpoint.stateDict(checkpointFile(pickle: pickle))
        XCTAssertEqual(tensors["w"], Tensor(shape: [2, 3], data: [1, 2, 3, 4, 5, 6]))
        XCTAssertEqual(tensors["t"], Tensor(shape: [3, 2], data: [1, 4, 2, 5, 3, 6]))
    }

    func testCheckpointFailsLoudly() {
        func assertFails(_ file: [UInt8], _ needle: String, line: UInt = #line) {
            XCTAssertThrowsError(try TorchCheckpoint(file), needle, line: line) { error in
                XCTAssertTrue("\(error)".contains(needle), "\(error)", line: line)
            }
        }
        let good = Pickle.stateDict([("w", Pickle.tensor())])

        // Only the four known globals may be named, and only two of them may be called.
        assertFails(
            checkpointFile(pickle: Pickle.stateDict([("w", Pickle.tensor(callable: Pickle.global("os", "system")))])),
            "global os system is not allowed")
        assertFails(
            checkpointFile(
                pickle: Pickle.stateDict([("w", Pickle.tensor(callable: Pickle.global("torch", "FloatStorage")))])),
            "torch FloatStorage is not callable")
        // Opcodes outside the state_dict subset: protocol 4 framing, NEWOBJ, a float.
        assertFails(checkpointFile(pickle: [0x80, 0x04, 0x95, 0, 0, 0, 0, 0, 0, 0, 0, 0x2E]), "protocol 4")
        assertFails(checkpointFile(pickle: [0x80, 0x02, 0x81, 0x2E]), "opcode 0x81 is not supported")
        assertFails(checkpointFile(pickle: [0x80, 0x02, 0x47, 0, 0, 0, 0, 0, 0, 0, 0, 0x2E]), "opcode 0x47")
        assertFails(checkpointFile(pickle: Array(good.dropLast(3))), "truncated")
        assertFails(checkpointFile(pickle: [0x80, 0x02] + Pickle.int(3) + [0x2E]), "not a single state_dict")
        assertFails(
            checkpointFile(pickle: Pickle.stateDict([("w", Pickle.int(3))])), "entry w is int, not a tensor")
        // Layouts that reach outside the storage, or disagree with the stored bytes.
        assertFails(checkpointFile(pickle: Pickle.stateDict([("w", Pickle.tensor(offset: 1))])), "past its storage")
        assertFails(
            checkpointFile(pickle: Pickle.stateDict([("w", Pickle.tensor(shape: [2, 3], strides: [4, 1]))])),
            "past its storage")
        assertFails(
            checkpointFile(pickle: Pickle.stateDict([("w", Pickle.tensor(count: 7, shape: [7], strides: [1]))])),
            "bytes for 7 elements")
        assertFails(
            checkpointFile(pickle: Pickle.stateDict([("w", Pickle.tensor(key: "9"))])), "no member archive/data/9")
        assertFails(
            checkpointFile(pickle: Pickle.stateDict([("w", Pickle.tensor(storage: "LongStorage"))])),
            "bytes for 6 elements")
        // Container problems.
        assertFails(storedZip([("archive/data.pkl", good)], damageCRC: true), "fails its CRC")
        assertFails(storedZip([("archive/data.pkl", good)], method: 8), "compression method 8")
        assertFails(storedZip([("archive/version", [0x33])]), "no data.pkl")
        assertFails(
            storedZip([
                ("a/data.pkl", good), ("a/byteorder", Array("big".utf8)), ("a/data/0", floatBytes([1, 2, 3, 4, 5, 6])),
            ]),
            "byte order big")
        assertFails(Array("not a checkpoint".utf8), "not a zip archive")
        assertFails([], "not a zip archive")
    }

    func testDamagedPicklesNeverCrash() {
        let good = Pickle.stateDict([
            ("w", Pickle.tensor()), ("t", Pickle.tensor(shape: [3, 2], strides: [1, 3])),
        ])
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 33)
        }
        var parsed = 0
        for round in 0..<600 {
            var pickle = good
            for _ in 0..<(1 + round % 3) {
                pickle[next() % pickle.count] = UInt8(next() & 255)
            }
            if round % 7 == 0 { pickle.removeLast(next() % pickle.count) }
            if (try? TorchCheckpoint(checkpointFile(pickle: pickle))) != nil { parsed += 1 }
        }
        XCTAssertLessThan(parsed, 600)
    }

    // MARK: - Layers

    func testConvLayerMatchesDirectSum() {
        var state: UInt64 = 42
        func random() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Int(state >> 40) % 2001 - 1000) / 1000
        }
        let cases: [(out: Int, inC: Int, k: Int, stride: Int, pad: Int, h: Int, w: Int)] = [
            (3, 2, 5, 1, 2, 7, 9), (4, 3, 3, 1, 1, 6, 5), (5, 3, 3, 2, 1, 8, 8), (2, 5, 3, 2, 1, 7, 10),
            (3, 2, 3, 3, 1, 9, 11), (2, 1, 1, 1, 0, 4, 4),
        ]
        for c in cases {
            let weight = Tensor(
                shape: [c.out, c.inC, c.k, c.k], data: (0..<c.out * c.inC * c.k * c.k).map { _ in random() })
            let bias = Tensor(shape: [c.out], data: (0..<c.out).map { _ in random() })
            let positive = Tensor(shape: [c.out], data: (0..<c.out).map { _ in abs(random()) + 0.5 })
            let affine = ChannelAffine(weight: positive, bias: bias, mean: bias, variance: positive)
            let layer = ConvLayer(
                weight: weight, bias: bias, affine: affine, stride: c.stride, padding: c.pad,
                inHeight: c.h, inWidth: c.w, negativeSlope: 0.1)
            let input = (0..<c.inC * c.h * c.w).map { _ in random() }

            let prepared = FloatBuffer(count: layer.preparedCount)
            let accumulator = FloatBuffer(count: layer.accumulatorCount)
            let output = FloatBuffer(count: layer.outputCount)
            // Two passes over the same buffers, as for consecutive windows.
            for _ in 0..<2 {
                input.withUnsafeBufferPointer { layer.prepare(input: $0.baseAddress!, into: prepared.pointer) }
                layer.run(prepared: prepared.pointer, accumulator: accumulator.pointer, output: output.pointer)
            }

            var expected: [Float] = []
            for o in 0..<c.out {
                for y in 0..<layer.outHeight {
                    for x in 0..<layer.outWidth {
                        var sum = Double(bias.data[o])
                        for i in 0..<c.inC {
                            for ky in 0..<c.k {
                                for kx in 0..<c.k {
                                    let sy = y * c.stride + ky - c.pad
                                    let sx = x * c.stride + kx - c.pad
                                    if sy < 0 || sy >= c.h || sx < 0 || sx >= c.w { continue }
                                    sum +=
                                        Double(weight.data[((o * c.inC + i) * c.k + ky) * c.k + kx])
                                        * Double(input[(i * c.h + sy) * c.w + sx])
                                }
                            }
                        }
                        let normalized = sum * affine.scale[o] + affine.shift[o]
                        expected.append(Float(normalized > 0 ? normalized : normalized * 0.1))
                    }
                }
            }
            assertClose(output.array(0..<layer.outputCount), expected, tolerance: 1e-5, "conv \(c)")
        }
    }

    func testSmallOperatorsMatchPyTorch() {
        let reference = Self.reference

        let lsb = reference["lsb"]!
        let values = floats(lsb["input"])
        var bits = [Float](repeating: -1, count: values.count)
        values.withUnsafeBufferPointer { DeepKernels.lsbPlane($0.baseAddress!, count: values.count, into: &bits) }
        // 76.5 and 2.5 round to the even neighbor, so their bit is 0.
        XCTAssertEqual(bits, floats(lsb["bits"]))

        let bilinear = reference["bilinear"]!
        let source = floats(bilinear["input"])
        assertClose(
            DeepKernels.bilinearResize(source, height: 3, width: 5, outHeight: 7, outWidth: 9),
            floats(bilinear["out7x9"]), tolerance: 1e-6, "bilinear 7x9")
        assertClose(
            DeepKernels.bilinearResize(source, height: 3, width: 5, outHeight: 6, outWidth: 10),
            floats(bilinear["out6x10"]), tolerance: 1e-6, "bilinear 6x10")

        let pool = reference["pool"]!
        let plane = floats(pool["input"])
        let (h, w) = (6, 7)
        var padded = [Float](repeating: 0, count: (h + 4) * (w + 4))
        for y in 0..<h {
            for x in 0..<w { padded[(y + 2) * (w + 4) + x + 2] = plane[y * w + x] }
        }
        var box = [Float](repeating: 0, count: h * w)
        DeepKernels.boxMean5(padded: padded, height: h, width: w, into: &box)
        XCTAssertEqual(box, floats(pool["box5"]))
        var scratch = [Float](repeating: 0, count: h * w)
        var pooled = [Float](repeating: 0, count: h * w)
        DeepKernels.maxPool3(plane, height: h, width: w, scratch: &scratch, into: &pooled)
        XCTAssertEqual(pooled, floats(pool["max3"]))
    }

    func testSpectralMatricesMatchTheFFTDefinition() {
        // The reference transform written out: mirror to 2n, real part of the DFT, scale.
        func mirroredDFT(_ x: [Double], sign: Double) -> [Double] {
            let n = x.count
            let v = x + x.reversed()
            return (0..<n).map { k in
                var sum = 0.0
                for (q, value) in v.enumerated() {
                    sum += value * cos(sign * 2 * Double.pi * Double(k * q) / Double(2 * n))
                }
                return sum
            }
        }
        for n in [8, 16] {
            let forward = FSNetLiteReference.forwardMatrix(n)
            let inverse = FSNetLiteReference.inverseMatrix(n)
            for j in 0..<n {
                var unit = [Double](repeating: 0, count: n)
                unit[j] = 1
                let column = mirroredDFT(unit, sign: -1)
                let scaled = unit.enumerated().map { k, v in v / (2 * cos(Double.pi * Double(k) / Double(2 * n))) }
                let back = mirroredDFT(scaled, sign: 1)
                for k in 0..<n {
                    let scale = 2 * cos(Double.pi * Double(k) / Double(2 * n))
                    XCTAssertEqual(Double(forward[k * n + j]), column[k] * scale, accuracy: 1e-6)
                    XCTAssertEqual(Double(inverse[k * n + j]), back[k] / Double(2 * n), accuracy: 1e-6)
                }
            }
        }

        // freq = A x A^T and residual = B (freq * mask) B^T against dct2 and idct2 of PyTorch.
        let n = 8
        let recorded = Self.reference["dct8"]!
        let forward = FSNetLiteReference.forwardMatrix(n)
        let inverse = FSNetLiteReference.inverseMatrix(n)
        let forwardT = FSNetLiteReference.transposed(forward, n)
        let inverseT = FSNetLiteReference.transposed(inverse, n)
        var a = [Float](repeating: 0, count: n * n)
        var freq = [Float](repeating: 0, count: n * n)
        DeepKernels.multiplySquare(forward, floats(recorded["input"]), size: n, into: &a)
        DeepKernels.multiplySquare(a, forwardT, size: n, into: &freq)
        assertClose(freq, floats(recorded["freq"]), tolerance: 1e-5, "dct2")
        let masked = zip(freq, floats(recorded["mask"])).map { $0 * $1 }
        var residual = [Float](repeating: 0, count: n * n)
        DeepKernels.multiplySquare(inverse, masked, size: n, into: &a)
        DeepKernels.multiplySquare(a, inverseT, size: n, into: &residual)
        assertClose(residual, floats(recorded["residual"]), tolerance: 1e-5, "idct2")
    }

    // MARK: - Networks

    private func specimenWindow(_ image: Raster, x: Int, y: Int) -> [Float] {
        let size = DeepModels.windowSize
        var window = [Float](repeating: 0, count: ReferenceNets.windowCount)
        for c in 0..<3 {
            for row in 0..<size {
                for column in 0..<size {
                    let sample = image.pixels[image.index(x + column, y + row, c)]
                    window[(c * size + row) * size + column] = Float(sample) / 255
                }
            }
        }
        return window
    }

    /// A window off the 8-bit grid: the first two planes sit on exact .5 ties of `x * 255`.
    private func syntheticWindow() -> [Float] {
        let size = DeepModels.windowSize
        var window = [Float](repeating: 0, count: ReferenceNets.windowCount)
        for y in 0..<size {
            for x in 0..<size {
                window[y * size + x] = (Float(x) * 2 + 0.5) / 255
                window[(size + y) * size + x] = (Float((x + y) % 7) + 0.5) / 255
                window[(2 * size + y) * size + x] = Float(y * 3 % 256) / 255
            }
        }
        return window
    }

    func testLogitsMatchPyTorch() throws {
        let models = ReferenceNets.load(directory: Repo.url("checkpoints"))
        let residual = try XCTUnwrap(models.residualCNN)
        let fsnet = try XCTUnwrap(models.fsnetLite)

        let image = try PNG.decode(try Repo.bytes("examples/specimen-hello.png")).rgb()
        let recorded = Self.reference["specimen_windows"]!.arrayValue!
        // Corner, center, and opposite corner of the specimen, then the synthetic window.
        var windows = recorded.map { specimenWindow(image, x: $0["x"]!.intValue!, y: $0["y"]!.intValue!) }
        var expectedResidual = recorded.map { Float($0["residual_cnn"]!.doubleValue!) }
        var expectedFSNet = recorded.map { Float($0["fsnet_lite"]!.doubleValue!) }
        windows.append(syntheticWindow())
        expectedResidual.append(Float(Self.reference["synthetic_window"]!["residual_cnn"]!.doubleValue!))
        expectedFSNet.append(Float(Self.reference["synthetic_window"]!["fsnet_lite"]!.doubleValue!))

        let gotResidual = try residual.logits(for: windows)
        let gotFSNet = try fsnet.logits(for: windows)
        XCTAssertEqual(gotResidual.count, windows.count)
        XCTAssertEqual(gotFSNet.count, windows.count)
        for i in 0..<windows.count {
            XCTAssertEqual(gotResidual[i], expectedResidual[i], accuracy: 1e-3, "residual_cnn window \(i)")
            XCTAssertEqual(gotFSNet[i], expectedFSNet[i], accuracy: 1e-3, "fsnet_lite window \(i)")
        }
        // One window at a time gives the same values as a batch: no state leaks between windows.
        XCTAssertEqual(try residual.logits(for: [windows[3]]), [gotResidual[3]])
        XCTAssertEqual(try fsnet.logits(for: [windows[3]]), [gotFSNet[3]])

        XCTAssertEqual(try residual.logits(for: []), [])
        XCTAssertThrowsError(try residual.logits(for: [[0, 1, 2]]))
        XCTAssertThrowsError(try fsnet.logits(for: [windows[0], []]))
    }

    func testLoadGivesNilForMissingOrUnusableFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "veilscan-deep-\(ProcessInfo.processInfo.processIdentifier)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let empty = ReferenceNets.load(directory: directory)
        XCTAssertNil(empty.residualCNN)
        XCTAssertNil(empty.fsnetLite)

        // A state_dict of another module, and a file that is not a checkpoint at all.
        try Data(try Repo.bytes(Self.fixtures + "views.pt")).write(
            to: directory.appendingPathComponent(ReferenceNets.residualCNNFile))
        try Data("PK".utf8).write(to: directory.appendingPathComponent(ReferenceNets.fsnetLiteFile))
        var problems: [String] = []
        let unusable = ReferenceNets.load(directory: directory, problems: &problems)
        XCTAssertNil(unusable.residualCNN)
        XCTAssertNil(unusable.fsnetLite)
        XCTAssertEqual(
            problems,
            [
                "residual_cnn.pt: checkpoint: tensor hp.weight is missing",
                "fsnet_lite.pt: checkpoint: not a zip archive",
            ])

        // The two checkpoints are not interchangeable.
        XCTAssertThrowsError(try ReferenceNets.fsnetLite(checkpoint: try Repo.bytes("checkpoints/residual_cnn.pt")))
    }
}
