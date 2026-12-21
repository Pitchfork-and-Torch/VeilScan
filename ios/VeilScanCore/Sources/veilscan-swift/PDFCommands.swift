import Foundation
import VeilScanCore

/// Findings, notes, artifacts, children, budget use, and stream spans of one PDF as JSON.
private func pdfReport(
    _ data: [UInt8], flags: FlagPattern, stopOnFlag: Bool, depth: Int, timing: Bool
) -> JSONValue {
    let budget = HuntBudget.load()
    let started = Date()
    let result = HuntBudget.use(budget) {
        PDFHunt.run(data, flags: flags, stopOnFlag: stopOnFlag, referenceDepth: depth)
    }
    let passSeconds = Date().timeIntervalSince(started)
    var o = JSONObject()
    o["findings"] = .array(result.findings.map { $0.toJSON() })
    o["notes"] = .array(result.notes.map { .string($0) })
    o["artifacts"] = .array(result.artifacts.map { .string($0) })
    var children: [JSONValue] = []
    for (label, blob) in result.recurse {
        var row = JSONObject()
        row["label"] = .string(label)
        row["length"] = .int(blob.count)
        row["sha256"] = .string(SHA256.hex(blob))
        if label.hasPrefix("pdf:image:") && PNG.isPNG(blob) {
            var png = JSONObject()
            if let image = try? PNG.decode(blob) {
                png["mode"] = .string(image.mode)
                png["width"] = .int(image.width)
                png["height"] = .int(image.height)
                png["pixels_sha256"] = .string(SHA256.hex(image.pixels))
            } else {
                png["error"] = .string("decode failed")
            }
            row["png"] = .object(png)
        }
        children.append(.object(row))
    }
    o["recurse"] = .array(children)
    var used = JSONObject()
    used["inflated"] = .int(budget.inflated)
    used["skipped"] = .array(
        budget.skipped.map { row in
            var s = JSONObject()
            s["what"] = .string(row.what)
            s["why"] = .string(row.why)
            return .object(s)
        })
    o["budget"] = .object(used)
    o["spans"] = .array(
        PDFHunt.streamSpans(data, referenceDepth: depth).map { .array([.int($0.0), .int($0.1)]) })
    if timing {
        o["pass_ms"] = .double((passSeconds * 1000).rounded())
    }
    return .object(o)
}

/// Run `body` on a thread with a stack of `kilobytes` and wait for it.
private func onSmallStack(_ kilobytes: Int, _ body: @escaping @Sendable () -> Void) {
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
        body()
        done.signal()
    }
    thread.stackSize = kilobytes * 1024
    thread.start()
    done.wait()
}

let pdfCommands: [String: CLICommand] = [
    // One JSON line per file. --list reads paths from a file, one per line. --py-depth sets
    // the Python frame depth of the reference call that the recursion limit is matched to.
    // --flag-re sets a custom flag pattern. --stack-kb runs the pass on a thread with a
    // stack of that size.
    "dev-pdf": { args in
        let (options, positional) = parseOptions(args, flags: ["stop-on-flag", "timing"])
        var paths = positional
        if let list = options["list"] {
            let text = String(decoding: readFile(list), as: UTF8.self)
            paths.append(contentsOf: text.split(separator: "\n").map(String.init))
        }
        guard !paths.isEmpty else {
            fail(
                "usage: dev-pdf FILE... [--list FILE] [--stop-on-flag] [--py-depth N] [--flag-re PATTERN] "
                    + "[--stack-kb N] [--timing]")
        }
        guard let flags = try? FlagPattern.compile(options["flag-re"]) else { fail("--flag-re does not compile") }
        var depth = PDFHunt.defaultReferenceDepth
        if let text = options["py-depth"] {
            guard let value = Int(text) else { fail("--py-depth needs a number") }
            depth = value
        }
        let stopOnFlag = options["stop-on-flag"] != nil
        let timing = options["timing"] != nil
        let files = paths
        let referenceDepth = depth
        let work: @Sendable () -> Void = {
            for path in files {
                let report = pdfReport(
                    readFile(path), flags: flags, stopOnFlag: stopOnFlag, depth: referenceDepth, timing: timing)
                printJSON(report, indent: nil)
                fflush(stdout)
            }
        }
        if let text = options["stack-kb"] {
            guard let kilobytes = Int(text), kilobytes >= 16 else { fail("--stack-kb needs a number, 16 or more") }
            onSmallStack(kilobytes, work)
        } else {
            work()
        }
    }
]
