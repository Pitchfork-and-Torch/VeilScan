import Foundation
import VeilScanCore

/// A path as the reference prints it: no "." parts, no doubled or trailing slash.
private func pathLabel(_ path: String) -> String {
    let parts = path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
    let body = parts.joined(separator: "/")
    if path.hasPrefix("/") { return "/" + body }
    return body.isEmpty ? "." : body
}

private func intOption(_ options: [String: String], _ name: String) -> Int? {
    guard let text = options[name] else { return nil }
    guard let value = Int(text) else { fail("option --\(name) needs an integer") }
    return value
}

private func wordlistOption(_ options: [String: String]) -> [[UInt8]]? {
    guard let path = options["wordlist"] else { return nil }
    guard let data = FileManager.default.contents(atPath: path) else { return [] }
    return HuntArchives.passwords(fromWordlist: [UInt8](data).utf8Lossy())
}

private func hexBytes(_ text: String) -> [UInt8] {
    var out: [UInt8] = []
    var high: UInt8?
    for c in text.utf8 {
        let v: UInt8
        switch c {
        case 0x30...0x39: v = c - 0x30
        case 0x61...0x66: v = c - 0x61 + 10
        case 0x41...0x46: v = c - 0x41 + 10
        default: continue
        }
        if let h = high {
            out.append(h << 4 | v)
            high = nil
        } else {
            high = v
        }
    }
    return out
}

/// One unit of the hunt core on one input, as JSON the reference can be compared with.
private func huntUnit(_ mode: String, _ data: [UInt8], _ cre: FlagPattern) -> JSONValue {
    func pairs(_ rows: [(String, [UInt8])]) -> JSONValue {
        .array(rows.map { .array([.string($0.0), .string($0.1.hexString())]) })
    }
    func decoded(_ rows: [HuntTransforms.Decoded]) -> JSONValue {
        .array(rows.map { .array([.string($0.data.hexString()), JSONValue($0.chain), JSONValue($0.flags)]) })
    }
    switch mode {
    case "structural": return pairs(HuntTransforms.structural(data))
    case "tokens": return pairs(HuntTransforms.tokens(data))
    case "cipher":
        return pairs(["rot13", "rot47", "reverse"].map { ($0, HuntTransforms.cipher($0, data)) })
    case "ladder": return decoded(HuntTransforms.ladder(data, cre))
    case "xor": return decoded(HuntTransforms.xorScan(data, cre))
    case "shape": return .bool(HuntTransforms.encodedShape(data.latin1String()))
    case "strings": return JSONValue(HuntStrings.extractStrings(data))
    case "text": return .bool(CaseHunt.looksLikeText(data))
    case "payload":
        return .array(
            HuntPayloads.inspectPayload(data, cre).map { hit in
                var o = JSONObject()
                o["kind"] = .string(hit.kind)
                o["flags"] = JSONValue(hit.flags)
                o["text"] = .string(hit.text)
                o["confidence"] = .double(hit.confidence)
                o["name"] = JSONValue(hit.name)
                o["offset"] = JSONValue(hit.offset)
                return .object(o)
            })
    case "carve":
        return .array(
            HuntCarve.carve(data).map { hit in
                var o = JSONObject()
                o["kind"] = .string(hit.kind)
                o["offset"] = .int(hit.offset)
                o["length"] = .int(hit.length)
                o["payload"] = .string(SHA256.hex(hit.payload))
                o["note"] = .string(hit.note)
                o["inner"] = .array(hit.innerFiles.map { .array([.string($0.name), .string(SHA256.hex($0.data))]) })
                o["member_notes"] = JSONValue(hit.memberNotes)
                return .object(o)
            })
    case "chunks":
        return .array(
            HuntChunks.extractChunks(data).map { hit in
                var o = JSONObject()
                o["family"] = .string(hit.family)
                o["method"] = .string(hit.method)
                o["key"] = .string(hit.key)
                o["text"] = .string(hit.text)
                o["offset"] = JSONValue(hit.offset)
                o["extra"] = .string(hit.extra)
                o["standard"] = .bool(hit.standard)
                return .object(o)
            })
    case "expand-zip", "expand-gzip", "expand-bzip2", "expand-xz", "expand-tar":
        let budget = HuntBudget()
        let members = HuntArchives.expand(data, kind: String(mode.dropFirst(7)), budget: budget)
        var o = JSONObject()
        o["members"] = .array(
            members.map { .array([.string($0.name), .string(SHA256.hex($0.data)), JSONValue($0.note)]) })
        o["notes"] = JSONValue(budget.notes())
        o["inflated"] = .int(budget.inflated)
        return .object(o)
    default:
        fail("unknown unit \(mode)")
    }
}

let huntCommands: [String: CLICommand] = [
    "hunt-unit": { args in
        // hunt-unit MODE CASES.json: CASES.json is a list of hex strings, the output one result per input.
        guard args.count == 2, case .array(let cases)? = try? JSONValue.parse(readFile(args[1])) else {
            fail("usage: hunt-unit MODE CASES.json")
        }
        var out: [JSONValue] = []
        for item in cases {
            guard case .string(let text) = item else { fail("cases must be hex strings") }
            out.append(huntUnit(args[0], hexBytes(text), FlagPattern.default))
        }
        printJSON(.array(out), indent: nil)
    },
    "hunt": { args in
        installPathOCR()
        let (options, paths) = parseOptions(args, flags: ["stop-on-flag", "deep", "no-budget", "trace"])
        guard paths.count == 1 else {
            fail(
                "usage: hunt PATH [--flag-re R] [--stop-on-flag] [--deep] [--budget-ms N] [--max-pixels N]"
                    + " [--no-budget] [--wordlist FILE] [--trace]")
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: paths[0], isDirectory: &isDirectory), isDirectory.boolValue {
            fail("path is a directory; use: veilscan case DIRECTORY")
        }
        // --trace: each pass and when it started, on stderr.
        let started = Date()
        let trace = RunControl(progress: { stage, fraction in
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let line = "\(ms) ms  \(fraction == nil ? "  " : "")\(stage)\n"
            FileHandle.standardError.write(Data(line.utf8))
        })
        let hunt = HuntOptions(
            flagPattern: options["flag-re"],
            stopOnFlag: options["stop-on-flag"] != nil,
            deep: options["deep"] != nil,
            wallMs: intOption(options, "budget-ms"),
            maxPixels: intOption(options, "max-pixels"),
            noBudget: options["no-budget"] != nil,
            wordlist: wordlistOption(options),
            control: options["trace"] != nil ? trace : .none
        )
        do {
            let result = try Hunt.run(data: readFile(paths[0]), path: pathLabel(paths[0]), options: hunt)
            printJSON(result.toJSON())
        } catch {
            fail("\(error)")
        }
    },
    "case": { args in
        installPathOCR()
        let (options, paths) = parseOptions(args, flags: ["deep", "include-text", "no-budget"])
        guard paths.count == 1 else {
            fail(
                "usage: case DIR [--flag-re R] [--deep] [--include-text] [--max-files N] [--budget-ms N]"
                    + " [--max-pixels N] [--no-budget] [--wordlist FILE]")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: paths[0], isDirectory: &isDirectory), isDirectory.boolValue else {
            fail("\(paths[0]) is not a directory")
        }
        let maxFiles = intOption(options, "max-files")
        if let maxFiles, maxFiles < 1 { fail("--max-files must be at least 1") }
        let wallMs = intOption(options, "budget-ms")
        let maxPixels = intOption(options, "max-pixels")
        do {
            _ = try Hunt.budget(wallMs: wallMs, maxPixels: maxPixels, noBudget: options["no-budget"] != nil)
        } catch {
            fail("\(error)")
        }
        let run = CaseOptions(
            flagPattern: options["flag-re"],
            deep: options["deep"] != nil,
            includeText: options["include-text"] != nil,
            maxFiles: maxFiles,
            wallMs: wallMs,
            maxPixels: maxPixels,
            noBudget: options["no-budget"] != nil,
            wordlist: wordlistOption(options)
        )
        printJSON(
            CaseHunt.run(folder: URL(fileURLWithPath: paths[0]), options: run, rootLabel: pathLabel(paths[0])))
    },
]
