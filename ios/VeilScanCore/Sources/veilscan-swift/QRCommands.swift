import Foundation
import VeilScanCore

/// Gray raster from a binary PGM (P5, maxval 255) or from any image the codec reads.
private func loadGray(_ path: String) -> (gray: [UInt8], width: Int, height: Int) {
    let data = readFile(path)
    if data.count > 2, data[0] == 0x50, data[1] == 0x35 {
        var fields = [Int]()
        var i = 2
        while fields.count < 3 && i < data.count {
            while i < data.count, data[i] == 0x20 || data[i] == 0x0A || data[i] == 0x0D || data[i] == 0x09 { i += 1 }
            if i < data.count, data[i] == 0x23 {
                while i < data.count, data[i] != 0x0A { i += 1 }
                continue
            }
            var value = 0
            var digits = 0
            while i < data.count, data[i] >= 0x30, data[i] <= 0x39 {
                value = value * 10 + Int(data[i] - 0x30)
                digits += 1
                i += 1
            }
            if digits == 0 { fail("bad PGM header in \(path)") }
            fields.append(value)
        }
        i += 1
        guard fields.count == 3, fields[2] == 255, data.count - i >= fields[0] * fields[1] else {
            fail("unsupported PGM in \(path)")
        }
        return (Array(data[i..<i + fields[0] * fields[1]]), fields[0], fields[1])
    }
    do {
        let rgb = try ImageCodec.decode(data).rgb()
        var gray = [UInt8](repeating: 0, count: rgb.width * rgb.height)
        for p in 0..<gray.count {
            let r = Int(rgb.pixels[p * 3])
            let g = Int(rgb.pixels[p * 3 + 1])
            let b = Int(rgb.pixels[p * 3 + 2])
            gray[p] = UInt8((r * 4899 + g * 9617 + b * 1868 + 8192) >> 14)
        }
        return (gray, rgb.width, rgb.height)
    } catch {
        fail("cannot decode \(path): \(error)")
    }
}

private func symbolJSON(_ symbol: QRCodeReader.Symbol) -> JSONValue {
    var o = JSONObject()
    o["text"] = .string(symbol.text)
    o["version"] = .int(symbol.version)
    o["level"] = .string(String(symbol.level))
    o["mask"] = .int(symbol.mask)
    o["mirrored"] = .bool(symbol.mirrored)
    o["corrected"] = .int(symbol.correctedCodewords)
    o["box"] = .array(symbol.box.map { .double($0) })
    return .object(o)
}

private func report(_ path: String, repeats: Int) -> JSONValue {
    let image = loadGray(path)
    var symbols = [QRCodeReader.Symbol]()
    let start = DispatchTime.now().uptimeNanoseconds
    let startCPU = clock()
    for _ in 0..<max(1, repeats) {
        symbols = QRCodeReader.symbols(gray: image.gray, width: image.width, height: image.height)
    }
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 / Double(max(1, repeats))
    let processor = Double(clock() - startCPU) / Double(CLOCKS_PER_SEC) * 1000 / Double(max(1, repeats))
    var o = JSONObject()
    o["file"] = .string(path)
    o["texts"] = .array(symbols.map { .string($0.text) })
    o["symbols"] = .array(symbols.map(symbolJSON))
    o["ms"] = .double((elapsed * 1000).rounded() / 1000)
    o["cpu_ms"] = .double((processor * 1000).rounded() / 1000)
    return .object(o)
}

let qrCommands: [String: CLICommand] = [
    // Symbols in one image (PGM or any supported picture), as JSON.
    "qr-decode": { args in
        let (options, files) = parseOptions(args)
        guard files.count == 1 else { fail("usage: qr-decode [--repeat N] FILE") }
        printJSON(report(files[0], repeats: Int(options["repeat"] ?? "1") ?? 1), indent: nil)
    },
    // One JSON line per image named in a list file.
    "qr-batch": { args in
        let (options, files) = parseOptions(args)
        guard files.count == 1 else { fail("usage: qr-batch [--repeat N] LIST") }
        let repeats = Int(options["repeat"] ?? "1") ?? 1
        let list = String(decoding: readFile(files[0]), as: UTF8.self)
        for line in list.split(separator: "\n") where !line.isEmpty {
            printJSON(report(String(line), repeats: repeats), indent: nil)
        }
    },
    // Finder patterns at the fixed threshold, for diagnosis.
    "qr-finders": { args in
        guard args.count == 1 else { fail("usage: qr-finders FILE") }
        let image = loadGray(args[0])
        let finders = QRCodeReader.finderPatterns(gray: image.gray, width: image.width, height: image.height)
        printJSON(.array(finders.map { .array($0.map { .double($0) }) }), indent: nil)
    },
    // Text of a module matrix given as rows of 0 and 1 (1 = dark), one row per line.
    "qr-matrix": { args in
        guard args.count == 1 else { fail("usage: qr-matrix FILE") }
        // Several matrices may follow one another, separated by an empty line.
        var rows = [[Bool]]()
        func flush() {
            if rows.isEmpty { return }
            var o = JSONObject()
            o["text"] = JSONValue(QRCodeReader.decode(matrix: rows))
            printJSON(.object(o), indent: nil)
            rows.removeAll()
        }
        for line in String(decoding: readFile(args[0]), as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty {
                flush()
            } else {
                rows.append(line.utf8.map { $0 == 0x31 })
            }
        }
        flush()
    },
]
