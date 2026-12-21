import Foundation
import VeilScanCore

let decodeCommands: [String: CLICommand] = [
    "decode": { args in
        // Same JSON as the reference `decode PATH --json --no-report`. With several paths
        // (or --lines) each result is one compact line prefixed by its path.
        let (options, paths) = parseOptions(args, flags: ["json", "no-report", "lines"])
        guard !paths.isEmpty else { fail("usage: decode PATH [PATH ...] [--lines]") }
        if paths.count == 1 && options["lines"] == nil {
            printJSON(KeylessDecoder.decode(readFile(paths[0])).toJSON())
            return
        }
        for path in paths {
            let json = KeylessDecoder.decode(readFile(path)).toJSON()
            print(path + "\t" + json.serialized(indent: nil, ensureASCII: true))
        }
    },
    "sniff-kind": { args in
        // One line per input: kind, archive kind or "-", MP3 check, LSB-safe flag.
        // With --prefixes N,M,... each file is also sniffed at those truncated lengths.
        let (options, paths) = parseOptions(args)
        let cuts = (options["prefixes"] ?? "").split(separator: ",").compactMap { Int($0) }
        var out = ""
        func emit(_ label: String, _ data: [UInt8]) {
            let kind = Container.sniffKind(data)
            out += "\(label)\t\(kind)\t\(Container.sniffArchive(data) ?? "-")\t"
            out += "\(Container.looksLikeMP3(data) ? 1 : 0)\t\(Container.lsbSafeKind(kind) ? 1 : 0)\n"
        }
        for path in paths {
            let data = readFile(path)
            emit(path, data)
            for cut in cuts where cut < data.count {
                emit("\(path)@\(cut)", Array(data[0..<cut]))
            }
        }
        FileHandle.standardOutput.write(Data(out.utf8))
    },
    "exif-dump": { args in
        // One line per input: the EXIF mapping in both read orders, or "nil".
        // Each entry is tag:kind:hex, where hex is the bytes or the UTF-8 of the Python text.
        func entries(_ list: [PillowExif.Entry]) -> String {
            list.map { entry -> String in
                let kind: String
                var payload = Array(PillowExif.pythonString(entry.value).utf8)
                switch entry.value {
                case .bytes(let b):
                    kind = "b"
                    payload = b
                case .string: kind = "s"
                case .int: kind = "i"
                case .double: kind = "d"
                case .other: kind = "o"
                }
                return "\(entry.tag):\(kind):\(payload.hexString())"
            }.joined(separator: ",")
        }
        var out = ""
        for path in args {
            let data = readFile(path)
            guard let plain = PillowExif.read(data), let pointerFirst = PillowExif.read(data, exifPointerFirst: true)
            else {
                out += "\(path)\tnil\n"
                continue
            }
            out += "\(path)\t\(entries(plain.ifd0))\t\(entries(plain.exifIFD))\t\(entries(pointerFirst.ifd0))\n"
        }
        FileHandle.standardOutput.write(Data(out.utf8))
    },
]
