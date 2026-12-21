import Foundation
import VeilScanCore

private func loadRunners(_ directory: String?) -> (residual: ResidualCNNReference?, fsnet: FSNetLiteReference?) {
    guard let directory else { fail("--checkpoints DIR is required") }
    let base = URL(fileURLWithPath: directory)
    func file(_ name: String) -> [UInt8]? {
        let path = base.appendingPathComponent(name).path
        return FileManager.default.fileExists(atPath: path) ? readFile(path) : nil
    }
    do {
        return (
            try file(ReferenceNets.residualCNNFile).map { try ResidualCNNReference(checkpoint: $0) },
            try file(ReferenceNets.fsnetLiteFile).map { try FSNetLiteReference(checkpoint: $0) }
        )
    } catch {
        fail("\(error)")
    }
}

private func logitArray(_ values: [Float]) -> JSONValue {
    .array(values.map { .double(Double($0)) })
}

private func writeStages(_ stages: [DeepStage], prefix: String, directory: String) {
    var index = JSONObject()
    for stage in stages {
        let data = stage.tensor.data.withUnsafeBufferPointer { Data(buffer: $0) }
        let name = "\(prefix).\(stage.name).f32"
        guard FileManager.default.createFile(atPath: directory + "/" + name, contents: data) else {
            fail("cannot write \(directory)/\(name)")
        }
        index[stage.name] = .array(stage.tensor.shape.map { .int($0) })
    }
    let text = JSONValue.object(index).serialized(indent: nil)
    _ = FileManager.default.createFile(atPath: "\(directory)/\(prefix).stages.json", contents: Data(text.utf8))
}

let deepCommands: [String: CLICommand] = [
    "dev-deep-checkpoint": { args in
        // Names, shapes, and a checksum of the Float32 values of every tensor in a state_dict.
        guard args.count == 1 else { fail("usage: dev-deep-checkpoint FILE") }
        do {
            let checkpoint = try TorchCheckpoint(readFile(args[0]))
            var tensors: [JSONValue] = []
            for name in checkpoint.names {
                let tensor = checkpoint.tensors[name]!
                let bytes = tensor.data.withUnsafeBufferPointer { [UInt8](Data(buffer: $0)) }
                tensors.append(
                    .object([
                        "name": .string(name), "shape": .array(tensor.shape.map { .int($0) }),
                        "sha256": .string(SHA256.hex(bytes)),
                    ]))
            }
            printJSON(.object(["tensors": .array(tensors)]), indent: nil)
        } catch {
            fail("\(error)")
        }
    },
    "dev-deep-logits": { args in
        // Logits of both networks for one 128 x 128 window of an image, top-left corner at (x, y).
        let (options, positional) = parseOptions(args)
        guard positional.count == 1 else {
            fail("usage: dev-deep-logits IMAGE --checkpoints DIR [--x N --y N]")
        }
        let size = DeepModels.windowSize
        guard let x = Int(options["x"] ?? "0"), let y = Int(options["y"] ?? "0") else {
            fail("--x and --y take integers")
        }
        let runners = loadRunners(options["checkpoints"])
        do {
            let image = try ImageCodec.decode(readFile(positional[0])).rgb()
            guard x >= 0, y >= 0, x + size <= image.width, y + size <= image.height else {
                fail("window \(x),\(y) does not fit in \(image.width) x \(image.height)")
            }
            var window = [Float](repeating: 0, count: ReferenceNets.windowCount)
            for c in 0..<3 {
                for row in 0..<size {
                    for column in 0..<size {
                        window[(c * size + row) * size + column] =
                            Float(image.pixels[image.index(x + column, y + row, c)]) / 255
                    }
                }
            }
            var o = JSONObject()
            o["x"] = .int(x)
            o["y"] = .int(y)
            o["residual_cnn"] = try runners.residual.map { .double(Double(try $0.logits(for: [window])[0])) } ?? .null
            o["fsnet_lite"] = try runners.fsnet.map { .double(Double(try $0.logits(for: [window])[0])) } ?? .null
            printJSON(.object(o), indent: nil)
        } catch {
            fail("\(error)")
        }
    },
    "dev-deep-windows": { args in
        // Logits for raw windows: little-endian Float32, 3 * 128 * 128 values per window, planar.
        // --stages DIR also writes the intermediate tensors of window --index (default 0).
        let (options, positional) = parseOptions(args)
        guard positional.count == 1 else {
            fail("usage: dev-deep-windows FILE --checkpoints DIR [--stages DIR --index N]")
        }
        let raw = readFile(positional[0])
        let per = ReferenceNets.windowCount
        guard !raw.isEmpty, raw.count % (per * 4) == 0 else { fail("file is not a whole number of windows") }
        var windows: [[Float]] = []
        raw.withUnsafeBytes { bytes in
            for w in 0..<raw.count / (per * 4) {
                var window = [Float](repeating: 0, count: per)
                for i in 0..<per {
                    let bits = bytes.loadUnaligned(fromByteOffset: (w * per + i) * 4, as: UInt32.self)
                    window[i] = Float(bitPattern: UInt32(littleEndian: bits))
                }
                windows.append(window)
            }
        }
        let runners = loadRunners(options["checkpoints"])
        do {
            var o = JSONObject()
            o["windows"] = .int(windows.count)
            if let runner = runners.residual {
                let start = Date()
                o["residual_cnn"] = logitArray(try runner.logits(for: windows))
                o["residual_cnn_seconds_per_window"] = .double(Date().timeIntervalSince(start) / Double(windows.count))
            }
            if let runner = runners.fsnet {
                let start = Date()
                o["fsnet_lite"] = logitArray(try runner.logits(for: windows))
                o["fsnet_lite_seconds_per_window"] = .double(Date().timeIntervalSince(start) / Double(windows.count))
            }
            if let directory = options["stages"] {
                guard let index = Int(options["index"] ?? "0"), index >= 0, index < windows.count else {
                    fail("--index is out of range")
                }
                if let runner = runners.residual {
                    writeStages(try runner.stages(for: windows[index]), prefix: "residual_cnn", directory: directory)
                }
                if let runner = runners.fsnet {
                    writeStages(try runner.stages(for: windows[index]), prefix: "fsnet_lite", directory: directory)
                }
            }
            printJSON(.object(o), indent: nil)
        } catch {
            fail("\(error)")
        }
    },
]
