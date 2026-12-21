import Foundation
import VeilScanCore

let scanNumericCommands: [String: CLICommand] = [
    "dev-numeric": devNumeric,
    "dev-dsp": devDSP,
    "dev-detectors": devDetectors,
]

private func doubles(_ value: JSONValue?) -> [Double] {
    (value?.arrayValue ?? []).map { $0.doubleValue ?? .nan }
}

private func json(_ values: [Double]) -> JSONValue {
    .array(values.map { JSONValue.double($0) })
}

private func json(_ values: [Int]) -> JSONValue {
    .array(values.map { JSONValue.int($0) })
}

private func plane(_ c: JSONValue) -> Plane {
    Plane(width: c["w"]?.intValue ?? 0, height: c["h"]?.intValue ?? 0, data: doubles(c["data"]))
}

private func raster(_ c: JSONValue) -> Raster {
    let bytes = (c["data"]?.arrayValue ?? []).map { UInt8($0.intValue ?? 0) }
    return Raster(
        width: c["w"]?.intValue ?? 0, height: c["h"]?.intValue ?? 0, channels: c["c"]?.intValue ?? 3,
        pixels: bytes)
}

private func border(_ name: String?) -> CVCompat.Border {
    switch name {
    case "reflect": return .reflect
    case "replicate": return .replicate
    default: return .reflect101
    }
}

/// FNV-1a over the little-endian bytes of each value, for comparing long streams.
private func fnv(_ values: [UInt64]) -> String {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for v in values {
        var x = v
        for _ in 0..<8 {
            h ^= x & 0xff
            h = h &* 0x0000_0100_0000_01b3
            x >>= 8
        }
    }
    return String(h, radix: 16)
}

private func runNumericCase(_ c: JSONValue) -> JSONValue {
    let op = c["op"]?.stringValue ?? ""
    switch op {
    case "blur":
        let out = CVCompat.gaussianBlur(
            plane(c), ksize: c["ksize"]?.intValue ?? 5, sigma: c["sigma"]?.doubleValue ?? 0)
        return json(out.data)
    case "filter":
        let out = CVCompat.filter2D(
            plane(c), kernel: doubles(c["kernel"]), kernelWidth: c["kw"]?.intValue ?? 0,
            kernelHeight: c["kh"]?.intValue ?? 0, border: border(c["border"]?.stringValue))
        return json(out.data)
    case "kernel":
        return json(CVCompat.getGaussianKernel(c["n"]?.intValue ?? 1, sigma: c["sigma"]?.doubleValue ?? 0))
    case "resize_f64":
        let out = CVCompat.resizeArea(plane(c), width: c["dw"]?.intValue ?? 1, height: c["dh"]?.intValue ?? 1)
        return json(out.data)
    case "resize_u8":
        let out = CVCompat.resizeArea(raster(c), width: c["dw"]?.intValue ?? 1, height: c["dh"]?.intValue ?? 1)
        return json(out.pixels.map { Int($0) })
    case "hsv":
        return json(CVCompat.rgbToHSV8(raster(c)).pixels.map { Int($0) })
    case "chi2":
        let xs = doubles(c["x"])
        let dfs = doubles(c["df"])
        var out = [Double]()
        for i in 0..<xs.count { out.append(Stats.chi2SF(xs[i], df: dfs[i])) }
        return json(out)
    case "gammaincc":
        let xs = doubles(c["x"])
        let a = doubles(c["a"])
        var out = [Double]()
        for i in 0..<xs.count { out.append(Stats.gammaincc(a[i], xs[i])) }
        return json(out)
    case "rng":
        var rng = NumPyRandom(seed: UInt64(c["seed"]?.intValue ?? 0))
        let n = c["n"]?.intValue ?? 0
        var raw = [UInt64]()
        for _ in 0..<4 { raw.append(rng.nextUInt64()) }
        let perm = rng.permutation(n)
        let lows = (0..<3).map { _ in Int(rng.integers(0, Int64(Swift.max(n, 1)))) }
        let uniform = rng.nextDouble()
        var out = JSONObject()
        out["raw"] = .array(raw.map { JSONValue.string(String($0, radix: 16)) })
        out["perm_hash"] = .string(fnv(perm.map { UInt64($0) }))
        out["perm_head"] = json(Array(perm.prefix(8)))
        out["integers"] = json(lows)
        out["uniform"] = .double(uniform)
        return .object(out)
    case "percentile":
        return .double(NP.percentile(doubles(c["data"]), c["q"]?.doubleValue ?? 50))
    case "median":
        return .double(NP.median(doubles(c["data"])))
    case "sum":
        return .double(NP.sum(doubles(c["data"])))
    case "variance":
        return .double(NP.variance(doubles(c["data"])))
    case "histogram":
        var range: (Double, Double)?
        if let r = c["range"]?.arrayValue, r.count == 2 {
            range = (r[0].doubleValue ?? 0, r[1].doubleValue ?? 0)
        }
        let h = NP.histogram(doubles(c["data"]), bins: c["bins"]?.intValue ?? 10, range: range)
        var out = JSONObject()
        out["counts"] = json(h.counts)
        out["edges"] = json(h.edges)
        out["density"] = json(NP.density(counts: h.counts, edges: h.edges))
        return .object(out)
    case "stats":
        let x = doubles(c["data"])
        var out = JSONObject()
        out["entropy"] = .double(DSP.entropy(x, bins: c["bins"]?.intValue ?? 256))
        out["kurtosis"] = .double(DSP.kurtosis(x))
        out["skewness"] = .double(DSP.skewness(x))
        out["lap_nll"] = .double(DSP.laplacianNegLogLike(x))
        return .object(out)
    case "corrcoef":
        return .double(NP.corrcoef(doubles(c["x"]), doubles(c["y"])))
    default:
        fail("unknown op \(op)")
    }
}

/// Run a JSON list of numeric cases and print the list of results.
private func devNumeric(_ args: [String]) {
    guard let path = args.first else { fail("usage: dev-numeric CASES.json") }
    let cases: JSONValue
    do {
        cases = try JSONValue.parse(readFile(path))
    } catch {
        fail("bad JSON: \(error)")
    }
    var out = [JSONValue]()
    for c in cases.arrayValue ?? [] { out.append(runNumericCase(c)) }
    printJSON(.array(out), indent: nil)
}

private func loadRGB(_ path: String) -> Raster {
    do {
        return try ImageCodec.decode(readFile(path)).rgb()
    } catch {
        fail("cannot decode \(path): \(error)")
    }
}

/// Scalar summaries of the DSP primitives on one image.
private func devDSP(_ args: [String]) {
    var lines = [JSONValue]()
    for path in args {
        let rgb = loadRGB(path)
        let gray = DSP.toGray(rgb)
        var out = JSONObject()
        out["file"] = .string(path)
        out["gray_sum"] = .double(NP.sum(gray.data))
        let ycc = DSP.rgbToYCbCr(rgb)
        out["cb_sum"] = .double(NP.sum(ycc.cb.data))
        out["cr_sum"] = .double(NP.sum(ycc.cr.data))
        let hsv = DSP.rgbToHSV(rgb)
        out["h_sum"] = .double(NP.sum(hsv.h.data))
        out["s_sum"] = .double(NP.sum(hsv.s.data))
        out["v_sum"] = .double(NP.sum(hsv.v.data))
        for k in [3, 5, 7, 15] {
            let hp = DSP.highpassResidual(gray, ksize: k)
            out["hp\(k)_abs_sum"] = .double(NP.sum(hp.data.map { abs($0) }))
        }
        let kv = DSP.kvResidual(gray)
        out["kv_abs_sum"] = .double(NP.sum(kv.data.map { abs($0) }))
        out["kv_kurtosis"] = .double(DSP.kurtosis(kv.data))
        out["kv_skewness"] = .double(DSP.skewness(kv.data))
        out["kv_lap_nll"] = .double(DSP.laplacianNegLogLike(kv.data))
        out["gray_entropy"] = .double(DSP.entropy(gray.data))
        out["gray_entropy64"] = .double(DSP.entropy(gray.data, bins: 64))
        let haar = DSP.haarDWT2(gray)
        out["haar_ll_sum"] = .double(NP.sum(haar.ll.data))
        out["haar_lh_abs"] = .double(NP.sum(haar.lh.data.map { abs($0) }))
        out["haar_hl_abs"] = .double(NP.sum(haar.hl.data.map { abs($0) }))
        out["haar_hh_abs"] = .double(NP.sum(haar.hh.data.map { abs($0) }))
        let blocks = DSP.blockView(gray, blockHeight: 8, blockWidth: 8)
        out["blocks"] = .int(blocks.blocks.count)
        out["block_last_sum"] = .double(blocks.blocks.last.map { NP.sum($0) } ?? 0)
        out["jpeg_blockiness"] = .double(DSP.jpegBlockiness(rgb))
        out["jpeg_like"] = .bool(DSP.jpegLike(rgb))
        lines.append(.object(out))
    }
    printJSON(.array(lines), indent: nil)
}

/// Sum of a heatmap weighted by position, so a misplaced value changes it.
private func weightedSum(_ values: [Double]) -> Double {
    var weighted = values
    for i in 0..<weighted.count { weighted[i] = values[i] * Double(i % 251 + 1) }
    return NP.sum(weighted)
}

/// Run the spatial and residual detectors on whole images, one JSON line per file.
///
/// `--names a,b,c` selects detectors. `--quality Q` sets the JPEG probe quality.
/// `--ela-recon-dir DIR` reads the recompressed image for `jpeg_ela` from DIR/<file name>
/// instead of encoding it.
private func devDetectors(_ args: [String]) {
    let (options, files) = parseOptions(args)
    if files.isEmpty { fail("usage: dev-detectors FILE... [--names a,b,c] [--quality Q] [--ela-recon-dir DIR]") }
    let quality = Int(options["quality"] ?? "95") ?? 95
    for path in files {
        let rgb = loadRGB(path)
        var ela = JpegELADetector(quality: quality)
        if let dir = options["ela-recon-dir"] {
            let reconPath = dir + "/" + (path as NSString).lastPathComponent
            let recon = loadRGB(reconPath)
            ela = JpegELADetector(quality: quality, roundtrip: { _, _ in recon })
        }
        var detectors: [any Detector] = SpatialDetectors.all
        for d in ResidualDetectors.all { detectors.append(d.name == "jpeg_ela" ? ela : d) }
        if let names = options["names"] {
            let wanted = names.split(separator: ",").map(String.init)
            detectors = wanted.compactMap { n in detectors.first { $0.name == n } }
        }
        var results = [JSONValue]()
        for d in detectors {
            let r = d.analyze(rgb, context: AnalyzeContext())
            guard case .object(var o) = r.toJSON() else { continue }
            o["score_full"] = .double(r.score)
            o["confidence_full"] = .double(r.confidence)
            if let hm = r.heatmap {
                o["hm_shape"] = .array([.int(hm.height), .int(hm.width)])
                o["hm_sum"] = .double(NP.sum(hm.data))
                o["hm_wsum"] = .double(weightedSum(hm.data))
            }
            results.append(.object(o))
        }
        var line = JSONObject()
        line["file"] = .string(path)
        line["results"] = .array(results)
        printJSON(.object(line), indent: nil)
    }
}
