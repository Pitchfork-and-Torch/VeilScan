import Foundation
import VeilScanCore

// Development subcommands for comparing the JPEG codec against the reference tools.
// Every command prints one JSON object per input line or path.

private func int16Bytes(_ values: [Int16]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: values.count * 2)
    for (i, v) in values.enumerated() {
        let u = UInt16(bitPattern: v)
        out[2 * i] = UInt8(u & 0xFF)
        out[2 * i + 1] = UInt8(u >> 8)
    }
    return out
}

private func uint16Bytes(_ values: [UInt16]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: values.count * 2)
    for (i, v) in values.enumerated() {
        out[2 * i] = UInt8(v & 0xFF)
        out[2 * i + 1] = UInt8(v >> 8)
    }
    return out
}

private func decodeReport(_ path: String) -> JSONValue {
    var object = JSONObject([("op", "decode"), ("path", .string(path))])
    do {
        let image = try JPEGCodec.decodeImage(readFile(path))
        object["mode"] = .string(image.mode)
        object["width"] = .int(image.width)
        object["height"] = .int(image.height)
        object["sha256"] = .string(SHA256.hex(image.pixels))
    } catch let error as ImageDecodeError {
        object["error"] = .string(error.message)
    } catch {
        object["error"] = .string("\(error)")
    }
    return .object(object)
}

private func dctReport(_ path: String) -> JSONValue {
    var object = JSONObject([("op", "dct"), ("path", .string(path))])
    do {
        let dct = try JPEGCodec.readDCT(readFile(path))
        object["width"] = .int(dct.width)
        object["height"] = .int(dct.height)
        var parts: [JSONValue] = []
        for component in dct.components {
            parts.append(
                .object(
                    JSONObject([
                        ("blocks_high", .int(component.blocksHigh)),
                        ("blocks_wide", .int(component.blocksWide)),
                        ("sha256", .string(SHA256.hex(int16Bytes(component.blocks)))),
                        ("qt_sha256", .string(SHA256.hex(uint16Bytes(component.quantTable)))),
                    ])))
        }
        object["components"] = .array(parts)
    } catch let error as ImageDecodeError {
        object["error"] = .string(error.message)
    } catch {
        object["error"] = .string("\(error)")
    }
    return .object(object)
}

private func grayReport(_ path: String, _ denominator: Int) -> JSONValue {
    var object = JSONObject([("op", "gray"), ("path", .string(path)), ("denominator", .int(denominator))])
    do {
        let raster = try JPEGCodec.decodeScaledGray(readFile(path), denominator: denominator)
        object["width"] = .int(raster.width)
        object["height"] = .int(raster.height)
        object["sha256"] = .string(SHA256.hex(raster.pixels))
    } catch let error as ImageDecodeError {
        object["error"] = .string(error.message)
    } catch {
        object["error"] = .string("\(error)")
    }
    return .object(object)
}

private func roundtripReport(_ path: String, _ width: Int, _ height: Int, _ quality: Int) -> JSONValue {
    var object = JSONObject([("op", "roundtrip"), ("path", .string(path)), ("quality", .int(quality))])
    let pixels = readFile(path)
    guard pixels.count == width * height * 3 else {
        object["error"] = "raw size mismatch"
        return .object(object)
    }
    let result = JPEGCodec.roundtrip(Raster(width: width, height: height, channels: 3, pixels: pixels), quality: quality)
    object["sha256"] = .string(SHA256.hex(result.pixels))
    return .object(object)
}

private func timed(_ label: String, _ body: () -> Void) {
    let start = Date()
    body()
    FileHandle.standardError.write(Data("\(label): \(String(format: "%.3f", Date().timeIntervalSince(start))) s\n".utf8))
}

let jpegCommands: [String: CLICommand] = [
    // jpeg-decode PATH...
    "jpeg-decode": { args in
        for path in args { printJSON(decodeReport(path), indent: nil) }
    },
    // jpeg-dct PATH...
    "jpeg-dct": { args in
        for path in args { printJSON(dctReport(path), indent: nil) }
    },
    // jpeg-gray DENOMINATOR PATH...
    "jpeg-gray": { args in
        guard let first = args.first, let denominator = Int(first) else { fail("usage: jpeg-gray DENOMINATOR PATH...") }
        for path in args.dropFirst() { printJSON(grayReport(path, denominator), indent: nil) }
    },
    // jpeg-roundtrip WIDTH HEIGHT QUALITY RAW_RGB_PATH
    "jpeg-roundtrip": { args in
        guard args.count == 4, let width = Int(args[0]), let height = Int(args[1]), let quality = Int(args[2]) else {
            fail("usage: jpeg-roundtrip WIDTH HEIGHT QUALITY RAW_RGB_PATH")
        }
        printJSON(roundtripReport(args[3], width, height, quality), indent: nil)
    },
    // jpeg-raw PATH OUT: decoded samples as a raw file. With --gray DENOMINATOR, the scaled gray decode.
    "jpeg-raw": { args in
        let (options, positional) = parseOptions(args)
        guard positional.count == 2 else { fail("usage: jpeg-raw [--gray DENOMINATOR] PATH OUT") }
        do {
            let pixels: [UInt8]
            if let gray = options["gray"] {
                pixels = try JPEGCodec.decodeScaledGray(readFile(positional[0]), denominator: Int(gray) ?? 8).pixels
            } else {
                pixels = try JPEGCodec.decodeImage(readFile(positional[0])).pixels
            }
            try Data(pixels).write(to: URL(fileURLWithPath: positional[1]))
        } catch let error as ImageDecodeError {
            fail(error.message)
        } catch {
            fail("\(error)")
        }
    },
    // jpeg-batch LIST: tab-separated lines "decode PATH", "dct PATH", "gray DEN PATH",
    // "roundtrip WIDTH HEIGHT QUALITY RAW_RGB_PATH".
    "jpeg-batch": { args in
        guard let list = args.first, let text = String(bytes: readFile(list), encoding: .utf8) else {
            fail("usage: jpeg-batch LIST")
        }
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t").map(String.init)
            switch fields.first {
            case "decode" where fields.count == 2:
                printJSON(decodeReport(fields[1]), indent: nil)
            case "dct" where fields.count == 2:
                printJSON(dctReport(fields[1]), indent: nil)
            case "gray" where fields.count == 3:
                printJSON(grayReport(fields[2], Int(fields[1]) ?? 8), indent: nil)
            case "roundtrip" where fields.count == 5:
                printJSON(
                    roundtripReport(fields[4], Int(fields[1]) ?? 0, Int(fields[2]) ?? 0, Int(fields[3]) ?? 0),
                    indent: nil)
            default:
                fail("bad batch line: \(line)")
            }
        }
    },
    // jpeg-time PATH: wall time of each entry point on one file.
    "jpeg-time": { args in
        guard let path = args.first else { fail("usage: jpeg-time PATH") }
        let data = readFile(path)
        timed("decodeImage") { _ = try? JPEGCodec.decodeImage(data) }
        timed("readDCT") { _ = try? JPEGCodec.readDCT(data) }
        timed("decodeScaledGray/8") { _ = try? JPEGCodec.decodeScaledGray(data, denominator: 8) }
        if let image = try? JPEGCodec.decodeImage(data), image.mode == "RGB" {
            let raster = Raster(width: image.width, height: image.height, channels: 3, pixels: image.pixels)
            timed("roundtrip q75") { _ = JPEGCodec.roundtrip(raster, quality: 75) }
        }
    },
]
