import Foundation
import VeilScanCore

typealias CLICommand = ([String]) -> Void

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

func readFile(_ path: String) -> [UInt8] {
    guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    return [UInt8](data)
}

func printJSON(_ value: JSONValue, indent: Int? = 2) {
    print(value.serialized(indent: indent, ensureASCII: false))
}

/// Split `--name value` and `--flag` options from positional arguments.
func parseOptions(_ args: [String], flags: Set<String> = []) -> (options: [String: String], positional: [String]) {
    var options: [String: String] = [:]
    var positional: [String] = []
    var i = 0
    while i < args.count {
        let a = args[i]
        if a.hasPrefix("--") {
            let key = String(a.dropFirst(2))
            if flags.contains(key) {
                options[key] = "true"
            } else if i + 1 < args.count {
                options[key] = args[i + 1]
                i += 1
            } else {
                fail("option \(a) needs a value")
            }
        } else {
            positional.append(a)
        }
        i += 1
    }
    return (options, positional)
}
