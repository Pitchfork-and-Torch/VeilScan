import Foundation
import VeilScanCore

let scanCommands: [String: CLICommand] = [
    "scan": scanCommand,
    "scan-load": scanLoad,
    "scan-probe": scanProbe,
]

/// usage: scan PATH [--tier T] [--threshold X] [--policy P] [--detectors a,b] [--checkpoints DIR]
/// Prints what `veilscan scan PATH --json` prints.
private func scanCommand(_ args: [String]) {
    let (options, positional) = parseOptions(args)
    guard let path = positional.first else {
        fail("usage: scan PATH [--tier T] [--threshold X] [--policy P] [--detectors a,b] [--checkpoints DIR]")
    }
    var scan = ScanOptions()
    if let tier = options["tier"] { scan.tier = tier }
    if let text = options["threshold"] {
        guard let value = Double(text) else { fail("scan: --threshold needs a number") }
        scan.threshold = value
    }
    if let policy = options["policy"] { scan.policy = policy }
    if let names = options["detectors"], !names.isEmpty {
        scan.detectors = names.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
    }
    if let dir = options["checkpoints"] {
        scan.models = ReferenceNets.load(directory: URL(fileURLWithPath: dir))
        scan.checkpointDirectory = dir
    }
    do {
        printJSON(try ScanEngine.analyze(data: readFile(path), options: scan).toJSON())
    } catch {
        fail("\(error)")
    }
}

/// usage: scan-load PATH OUT.rgb
/// Writes the 8-bit RGB pixels a scan of PATH works on, and prints their size.
private func scanLoad(_ args: [String]) {
    guard args.count == 2 else { fail("usage: scan-load PATH OUT.rgb") }
    do {
        let rgb = try ImageLoading.loadRGB(readFile(args[0]))
        try Data(rgb.pixels).write(to: URL(fileURLWithPath: args[1]))
        printJSON(["width": .int(rgb.width), "height": .int(rgb.height)], indent: nil)
    } catch {
        fail("\(error)")
    }
}

private func doubles(_ value: JSONValue?, _ what: String) -> [Double] {
    guard let items = value?.arrayValue else { fail("scan-probe: missing array \(what)") }
    return items.map { $0.doubleValue ?? .nan }
}

private func jsonArray(_ values: [Double]) -> JSONValue {
    .array(values.map(JSONValue.double))
}

/// Numeric primitives on a JSON request, for checking them against NumPy and OpenCV.
/// usage: scan-probe REQUEST.json, where the request is {"op": ..., ...}.
private func scanProbe(_ args: [String]) {
    guard let path = args.first else { fail("usage: scan-probe REQUEST.json") }
    guard let request = try? JSONValue.parse(readFile(path)) else { fail("scan-probe: bad JSON") }
    let op = request["op"]?.stringValue ?? ""
    let rows = request["rows"]?.intValue ?? 0
    let cols = request["cols"]?.intValue ?? 0
    switch op {
    case "fft":
        let re = doubles(request["re"], "re")
        let im = request["im"] == nil ? [Double](repeating: 0, count: re.count) : doubles(request["im"], "im")
        let out = FFT.fft(re: re, im: im)
        printJSON(["re": jsonArray(out.re), "im": jsonArray(out.im)], indent: nil)
    case "rfft":
        let out = FFT.rfft(doubles(request["x"], "x"))
        printJSON(["re": jsonArray(out.re), "im": jsonArray(out.im)], indent: nil)
    case "fft2":
        let out = FFT.fft2(doubles(request["x"], "x"), width: cols, height: rows)
        printJSON(["re": jsonArray(out.re), "im": jsonArray(out.im)], indent: nil)
    case "shifted_mag":
        let out = FFT.shiftedMagnitude2D(doubles(request["x"], "x"), width: cols, height: rows)
        printJSON(["mag": jsonArray(out)], indent: nil)
    case "singular_values":
        let out = LinearAlgebra.singularValues(doubles(request["a"], "a"), rows: rows, cols: cols)
        printJSON(["s": jsonArray(out)], indent: nil)
    case "right_vectors":
        let out = LinearAlgebra.rightSingularVectors(doubles(request["a"], "a"), rows: rows, cols: cols)
        printJSON(["s": jsonArray(out.s), "vt": jsonArray(out.vt)], indent: nil)
    case "lstsq":
        let out = LinearAlgebra.leastSquares(doubles(request["a"], "a"), rows: rows, cols: cols, doubles(request["b"], "b"))
        printJSON(["x": jsonArray(out)], indent: nil)
    case "dct8":
        let values = doubles(request["x"], "x").map { Float($0) }
        var out: [Double] = []
        var start = 0
        while start + 64 <= values.count {
            out.append(contentsOf: SpectralDSP.dct8x8(Array(values[start..<start + 64])).map(Double.init))
            start += 64
        }
        printJSON(["y": jsonArray(out)], indent: nil)
    default:
        fail("scan-probe: unknown op \(op)")
    }
}
