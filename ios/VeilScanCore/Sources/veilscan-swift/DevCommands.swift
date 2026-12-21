import Foundation
import VeilScanCore

let devCommands: [String: CLICommand] = [
    "version": { _ in print(VeilScanInfo.engineVersion) },
    "dev-sha256": { args in
        guard args.count == 1 else { fail("usage: dev-sha256 FILE") }
        print(SHA256.hex(readFile(args[0])))
    },
    "dev-inflate": { args in
        guard args.count == 3, let limit = Int(args[2]) else { fail("usage: dev-inflate FILE zlib|raw|gzip LIMIT") }
        let format: Inflate.Format = args[1] == "raw" ? .raw : (args[1] == "gzip" ? .gzip : .zlib)
        let data = readFile(args[0])
        let (out, capped) = inflateCapped(data, limit: limit, format: format)
        let whole = Inflate.decode(data, format: format)
        var o = JSONObject()
        o["sha256"] = JSONValue(out.map { SHA256.hex($0) })
        o["capped"] = .bool(capped)
        o["consumed"] = whole.finished ? .int(whole.consumed) : .null
        printJSON(.object(o), indent: nil)
    },
    "dev-image": { args in
        // Mode, size, and the SHA-256 of the RGB and RGBA pixels.
        guard args.count == 1 else { fail("usage: dev-image FILE") }
        var o = JSONObject()
        do {
            let image = try ImageCodec.decode(readFile(args[0]))
            o["format"] = .string(image.format)
            o["mode"] = .string(image.mode)
            o["width"] = .int(image.width)
            o["height"] = .int(image.height)
            o["rgb_sha256"] = .string(SHA256.hex(image.rgb().pixels))
            o["rgba_sha256"] = .string(SHA256.hex(image.rgba().pixels))
        } catch {
            o["error"] = .string("\(error)")
        }
        printJSON(.object(o), indent: nil)
    },
]
