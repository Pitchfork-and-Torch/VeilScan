import Foundation
import VeilScanCore

private func sizeValue(_ width: Int, _ height: Int) -> JSONValue {
    .array([.int(width), .int(height)])
}

/// Hashes of one decoded image: native samples, RGB and RGBA.
private func describe(_ image: DecodedImage) -> JSONObject {
    var o = JSONObject()
    o["mode"] = .string(image.mode)
    o["size"] = sizeValue(image.width, image.height)
    var native = image.pixels
    if let wide = image.samples16 {
        native = []
        native.reserveCapacity(wide.count * 2)
        for v in wide {
            native.append(UInt8(v & 255))
            native.append(UInt8(v >> 8))
        }
    }
    o["pixels"] = .string(SHA256.hex(native))
    o["rgb"] = .string(SHA256.hex(image.rgb().pixels))
    o["rgba"] = .string(SHA256.hex(image.rgba().pixels))
    if image.mode == "P", let palette = image.palette { o["palette"] = .string(SHA256.hex(palette)) }
    // The RGBA array the hunt passes build: gray and RGB transparency is not applied there.
    if image.mode == "L" {
        var flat = [UInt8](repeating: 255, count: image.pixels.count * 4)
        for (i, v) in image.pixels.enumerated() {
            flat[i * 4] = v
            flat[i * 4 + 1] = v
            flat[i * 4 + 2] = v
        }
        o["arr"] = .string(SHA256.hex(flat))
    } else if image.mode == "RGB" {
        let n = image.pixels.count / 3
        var flat = [UInt8](repeating: 255, count: n * 4)
        for i in 0..<n {
            flat[i * 4] = image.pixels[i * 3]
            flat[i * 4 + 1] = image.pixels[i * 3 + 1]
            flat[i * 4 + 2] = image.pixels[i * 3 + 2]
        }
        o["arr"] = .string(SHA256.hex(flat))
    } else {
        o["arr"] = o["rgba"]
    }
    return o
}

private func dump(_ path: String, frames: Bool) -> JSONObject {
    let data = readFile(path)
    var o = JSONObject()
    o["file"] = .string(path)
    o["sniff"] = ImageCodec.sniffFormat(data).map { .string($0) } ?? .null
    if let size = ImageCodec.declaredSize(data) {
        o["declared"] = sizeValue(size.width, size.height)
    } else {
        o["declared"] = .null
    }
    do {
        let image = try ImageCodec.decode(data)
        o["format"] = .string(image.format)
        o.merge(describe(image))
        do {
            let orientation = try EXIF.orientationChecked(in: data)
            o["orientation"] = orientation.map { .int($0) } ?? .null
            if let orientation, orientation >= 2 && orientation <= 8 {
                o["transposed"] = .object(describe(image.exifTransposed(orientation)))
            }
        } catch {
            o["orientation_error"] = .string("\(error)")
        }
    } catch {
        o["error"] = .string("\(error)")
    }
    if frames {
        do {
            let reader = try ImageFrames(data)
            o["n_frames"] = .int(reader.count)
            var list: [JSONValue] = []
            for i in 0..<reader.count {
                do {
                    list.append(.object(describe(try reader.frame(at: i))))
                } catch {
                    var e = JSONObject()
                    e["error"] = .string("\(error)")
                    list.append(.object(e))
                    break
                }
            }
            o["frames"] = .array(list)
        } catch {
            o["frames_error"] = .string("\(error)")
        }
    }
    return o
}

let formatCommands: [String: CLICommand] = [
    "fmt-dump": { args in
        // One JSON line per file: format, mode, size, pixel hashes, orientation and every frame.
        let (options, positional) = parseOptions(args, flags: ["no-frames"])
        var paths = positional
        if let list = options["list"] {
            let text = String(decoding: readFile(list), as: UTF8.self)
            paths += text.split(separator: "\n").map(String.init)
        }
        guard !paths.isEmpty else { fail("usage: fmt-dump [--no-frames] [--list FILE] PATH...") }
        for path in paths {
            printJSON(.object(dump(path, frames: options["no-frames"] == nil)), indent: nil)
        }
    },
    "fmt-orient": { args in
        // One JSON line per file: the EXIF orientation, without decoding pixels.
        let (options, positional) = parseOptions(args)
        var paths = positional
        if let list = options["list"] {
            paths += String(decoding: readFile(list), as: UTF8.self).split(separator: "\n").map(String.init)
        }
        for path in paths {
            var o = JSONObject()
            o["file"] = .string(path)
            do {
                o["orientation"] = try EXIF.orientationChecked(in: readFile(path)).map { .int($0) } ?? .null
            } catch {
                o["error"] = .string("\(error)")
            }
            printJSON(.object(o), indent: nil)
        }
    },
    "fmt-transpose": { args in
        // The RGB hash of an image turned for each EXIF orientation 1...8.
        guard args.count == 1 else { fail("usage: fmt-transpose FILE") }
        var o = JSONObject()
        do {
            let image = try ImageCodec.decode(readFile(args[0]))
            for orientation in 1...8 {
                let turned = image.exifTransposed(orientation)
                var one = JSONObject()
                one["size"] = sizeValue(turned.width, turned.height)
                one["pixels"] = .string(SHA256.hex(turned.pixels))
                one["rgb"] = .string(SHA256.hex(image.rgb().exifTransposed(orientation).pixels))
                o["\(orientation)"] = .object(one)
            }
        } catch {
            o["error"] = .string("\(error)")
        }
        printJSON(.object(o), indent: nil)
    },
    "fmt-exif": { args in
        // The EXIF directories of a file, in Pillow's order and typing.
        guard args.count == 1 else { fail("usage: fmt-exif FILE") }
        func value(_ v: EXIFValue) -> JSONValue {
            switch v {
            case .bytes(let b): return .object(["bytes": .string(b.hexString())])
            case .string(let s): return .object(["str": .string(s.latin1Bytes()?.hexString() ?? "")])
            case .int(let i): return .int(i)
            case .double(let d): return .object(["float": .string(PyFormat.repr(d))])
            case .rational(let n, let d): return .object(["rational": .array([.int(n), .int(d)])])
            case .list(let items): return .array(items.map(value))
            }
        }
        func entries(_ list: [EXIFEntry]) -> JSONValue {
            .array(list.map { .array([.int($0.tag), value($0.value)]) })
        }
        var o = JSONObject()
        let data = readFile(args[0])
        if let block = EXIF.payload(in: data), let directory = EXIF.parse(block) {
            o["ifd0"] = entries(directory.entries)
            o["exif"] = entries(directory.exif)
            o["gps"] = entries(directory.gps)
            o["ifd1"] = entries(directory.thumbnail)
        }
        printJSON(.object(o), indent: nil)
    },
]
