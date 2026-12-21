import Foundation

/// Folder hunt. One report that lists every file that was seen.
///
/// Files are chosen by their content, not their name. Every file that is seen gets a row:
/// hunted, skipped with the reason, or failed with the error. Nothing is dropped without a
/// row. Port of `veilscan.hunt.case` with no output directory and one worker.
public struct CaseOptions: Sendable {
    /// Override of the flag pattern. Nil or empty keeps the default.
    public var flagPattern: String?
    public var deep: Bool
    /// Also hunt plain text files.
    public var includeText: Bool
    /// File cap. Nil keeps the default.
    public var maxFiles: Int?
    /// Wall budget per file in milliseconds. Nil keeps the default.
    public var wallMs: Int?
    public var maxPixels: Int?
    /// Lift every per-file cap.
    public var noBudget: Bool
    /// Passwords tried on encrypted zip members, in order.
    public var wordlist: [[UInt8]]?
    /// Cancellation and progress. Progress is reported once per hunted file, with its relative path.
    public var control: RunControl
    public var passphrase: String?

    public init(
        flagPattern: String? = nil, deep: Bool = false, includeText: Bool = false, maxFiles: Int? = nil,
        wallMs: Int? = nil, maxPixels: Int? = nil, noBudget: Bool = false, wordlist: [[UInt8]]? = nil,
        control: RunControl = .none, passphrase: String? = nil
    ) {
        self.flagPattern = flagPattern
        self.deep = deep
        self.includeText = includeText
        self.maxFiles = maxFiles
        self.wallMs = wallMs
        self.maxPixels = maxPixels
        self.noBudget = noBudget
        self.wordlist = wordlist
        self.control = control
        self.passphrase = passphrase
    }
}

/// One file of a case run: where to read it, and its path relative to the case root ("a/b.png").
public struct CaseFile {
    public var url: URL
    public var rel: String

    public init(url: URL, rel: String) {
        self.url = url
        self.rel = rel
    }
}

public enum CaseHunt {
    public static let schema = 2

    static let head = 64 * 1024
    static let block = 1 << 20
    static let cancelled = "run cancelled"

    /// Hunt every carrier under `folder`. Files are walked and ordered as the reference does:
    /// by path, component by component, without following a link to a directory.
    /// `rootLabel` is the folder as the report should name it; the default is its path.
    public static func run(folder: URL, options: CaseOptions = CaseOptions(), rootLabel: String? = nil) -> JSONValue {
        run(files: walk(folder), rootLabel: rootLabel ?? folder.path, options: options)
    }

    /// Hunt the given files in the given order. `rootLabel` is the case path of the report.
    public static func run(files: [CaseFile], rootLabel: String, options: CaseOptions = CaseOptions()) -> JSONValue {
        let started = DispatchTime.now().uptimeNanoseconds
        let control = options.control
        let caps = CaseLimits()
        let fileCap = options.maxFiles ?? caps.maxFiles
        let sizeCap = caps.maxFileBytes

        // A bad option fails each file with the reason, as a bad flag pattern does in the reference.
        var setupError: (type: String, text: String)?
        var limits = HuntLimits()
        var cre = FlagPattern.default
        do {
            limits = try Hunt.budget(wallMs: options.wallMs, maxPixels: options.maxPixels, noBudget: options.noBudget)
                .limits
            cre = try Hunt.compile(options.flagPattern)
        } catch let error as HuntError {
            switch error {
            case .badParameter(let text): setupError = ("BadParameter", text)
            case .badFlagPattern(let text): setupError = ("error", "bad flag pattern \(text)")
            }
        } catch {
            setupError = ("error", "\(error)")
        }
        let limitsJSON = HuntBudget(limits: limits).limitsJSON()

        var rows: [Row] = []
        var jobs: [(row: Int, url: URL)] = []
        var firstBySha: [String: Int] = [:]
        var chosen = 0
        var stopped = false

        for file in files {
            var row = Row(path: join(rootLabel, file.rel), name: lastComponent(file.rel), rel: file.rel)
            defer { rows.append(row) }
            if row.name.hasPrefix(".") {
                row.skip("hidden file")
                continue
            }
            if stopped || control.isCancelled() {
                stopped = true
                row.skip(cancelled)
                continue
            }
            let headBytes: [UInt8]
            do {
                let size = try fileSize(file.url)
                row.size = size
                if size <= 0 {
                    row.skip("empty file")
                    continue
                }
                if size > sizeCap {
                    row.skip("size \(size) is over the case cap \(sizeCap)")
                    continue
                }
                headBytes = try readHead(file.url, head)
            } catch {
                row.fail(osError(error, path: row.path))
                continue
            }
            let kind = Container.sniffKind(headBytes)
            row.kind = kind
            if kind == "unknown" && !options.includeText && looksLikeText(headBytes) {
                row.kind = "text"
                row.skip("plain text; --include-text hunts it")
                continue
            }
            if chosen >= fileCap {
                row.skip("file cap \(fileCap) reached")
                continue
            }
            let sha: String
            do {
                guard let digest = try digest(file.url, control) else {
                    stopped = true
                    row.skip(cancelled)
                    continue
                }
                sha = digest
            } catch {
                row.fail(osError(error, path: row.path))
                continue
            }
            row.sha256 = sha
            if let first = firstBySha[sha] {
                // Filled from the first copy once it is hunted.
                row.duplicateOf = rows[first].rel
                continue
            }
            firstBySha[sha] = rows.count
            chosen += 1
            jobs.append((rows.count, file.url))
        }

        let inner = RunControl(isCancelled: control.isCancelled)
        for (n, job) in jobs.enumerated() {
            if stopped || control.isCancelled() {
                stopped = true
                rows[job.row].skip(cancelled)
                continue
            }
            control.progress(rows[job.row].rel, Double(n) / Double(jobs.count))
            let t0 = DispatchTime.now().uptimeNanoseconds
            func elapsed() -> Double {
                PyFormat.round(Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0, 1)
            }
            if let setupError {
                rows[job.row].fail(setupError)
                rows[job.row].elapsedMs = elapsed()
                continue
            }
            let budget = HuntBudget(limits: limits)
            let result: HuntResult
            do {
                let (data, size) = try readCapped(job.url, budget.maxInputBytes)
                result = Hunt.run(
                    data: data, path: rows[job.row].path, budget: budget, cre: cre, flagPattern: options.flagPattern,
                    stopOnFlag: false, deep: options.deep, wordlist: options.wordlist, control: inner, fullSize: size,
                    // The case run of the reference has two frames above each hunt.
                    referenceDepth: HuntContext.topReferenceDepth + 2, passphrase: options.passphrase)
            } catch {
                rows[job.row].fail(osError(error, path: rows[job.row].path))
                rows[job.row].elapsedMs = elapsed()
                continue
            }
            rows[job.row].kind = result.kind
            rows[job.row].size = result.size
            rows[job.row].status = result.status()
            rows[job.row].summary = result.summary()
            rows[job.row].hitCount = result.hits().count
            rows[job.row].infoCount = result.infos().count
            rows[job.row].flags = result.flags
            rows[job.row].elapsedMs = PyFormat.round(result.elapsedMs, 1)
            rows[job.row].complete = result.complete
        }

        for i in rows.indices {
            guard rows[i].duplicateOf != nil, rows[i].status != "failed", let sha = rows[i].sha256,
                let firstIndex = firstBySha[sha]
            else { continue }
            let first = rows[firstIndex]
            rows[i].kind = first.kind
            rows[i].status = first.status
            rows[i].hitCount = first.hitCount
            rows[i].infoCount = first.infoCount
            rows[i].complete = first.complete
            rows[i].flags = first.flags
            rows[i].reason = first.reason
            rows[i].summary = "same content as \(first.rel): \(first.summary)"
        }

        var flags: [String] = []
        for row in rows {
            for flag in row.flags where !flags.contains(flag) { flags.append(flag) }
        }
        let hunted = rows.filter { $0.status == "flags" || $0.status == "findings" || $0.status == "empty" }
        let skipped = rows.filter { $0.status == "skipped" }
        let failed = rows.filter { $0.status == "failed" }
        let duplicates = rows.filter { !($0.duplicateOf ?? "").isEmpty }
        var notes: [String] = []
        for row in skipped { notes.append("skip \(row.rel): \(row.reason ?? "")") }
        for row in failed { notes.append("failed \(row.rel): \(row.error ?? "")") }
        let incomplete = hunted.filter { !$0.complete }
        if !incomplete.isEmpty {
            notes.append("\(incomplete.count) files hit a budget cap; see each findings.json for the skipped steps")
        }
        let status = !flags.isEmpty ? "flags" : (hunted.contains { $0.status == "findings" } ? "findings" : "empty")
        let capped = skipped.contains { ($0.reason ?? "").contains("file cap") }

        var report = JSONObject()
        report["schema_version"] = .int(schema)
        report["path"] = .string(rootLabel)
        report["status"] = .string(status)
        report["file_count"] = .int(hunted.count)
        report["seen_count"] = .int(rows.count)
        report["skipped_count"] = .int(skipped.count)
        report["failed_count"] = .int(failed.count)
        report["duplicate_count"] = .int(duplicates.count)
        report["complete"] = .bool(failed.isEmpty && incomplete.isEmpty && !capped && !stopped)
        report["flag_count"] = .int(flags.count)
        report["flags"] = JSONValue(flags)
        report["summary"] = .string(summary(flags, hunted.count, skipped.count, failed.count))
        report["elapsed_ms"] = .double(
            PyFormat.round(Double(DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000.0, 1))
        report["workers"] = .int(1)
        report["budget"] = .object(limitsJSON)
        report["notes"] = JSONValue(Array(notes.prefix(200)))
        report["files"] = .array(rows.map { $0.toJSON() })
        return .object(report)
    }

    static func summary(_ flags: [String], _ hunted: Int, _ skipped: Int, _ failed: Int) -> String {
        var tail = ""
        if skipped > 0 { tail += "  \(skipped) skipped" }
        if failed > 0 { tail += "  \(failed) failed" }
        if !flags.isEmpty {
            let head = flags.count == 1 ? "1 flag  \(flags[0])" : "\(flags.count) flags  \(flags[0])"
            return head + tail
        }
        if hunted > 0 { return "\(hunted) files  no FLAG{}" + tail }
        return "no files" + tail
    }

    // MARK: - Rows

    struct Row {
        var path: String
        var name: String
        var rel: String
        var sha256: String?
        var kind: String?
        var size: Int?
        var status = "skipped"
        var summary = ""
        var hitCount = 0
        var infoCount = 0
        var flags: [String] = []
        var elapsedMs = 0.0
        var complete = true
        var duplicateOf: String?
        var reason: String?
        var error: String?

        mutating func skip(_ why: String) {
            status = "skipped"
            reason = why
            summary = "skipped: \(why)"
        }

        mutating func fail(_ failure: (type: String, text: String)) {
            status = "failed"
            error = "\(failure.type): \(failure.text)".pyPrefix(300)
            summary = "failed: \(failure.type)"
            complete = false
        }

        func toJSON() -> JSONValue {
            var d = JSONObject()
            d["path"] = .string(path)
            d["name"] = .string(name)
            d["rel"] = .string(rel)
            d["sha256"] = JSONValue(sha256)
            d["kind"] = JSONValue(kind)
            d["size"] = JSONValue(size)
            d["status"] = .string(status)
            d["summary"] = .string(summary)
            d["hit_count"] = .int(hitCount)
            d["info_count"] = .int(infoCount)
            d["flags"] = JSONValue(flags)
            d["elapsed_ms"] = .double(elapsedMs)
            d["complete"] = .bool(complete)
            d["duplicate_of"] = JSONValue(duplicateOf)
            if let reason { d["reason"] = .string(reason) }
            if let error { d["error"] = .string(error) }
            return .object(d)
        }
    }

    // MARK: - Text check

    /// True for plain text: UTF-8 or BOM-marked UTF-16, and nearly all printable.
    public static func looksLikeText(_ head: [UInt8]) -> Bool {
        if head.isEmpty { return false }
        var scalars: [Unicode.Scalar] = []
        if head.count >= 2 && ((head[0] == 0xFF && head[1] == 0xFE) || (head[0] == 0xFE && head[1] == 0xFF)) {
            guard let decoded = utf16Scalars(head, littleEndian: head[0] == 0xFF) else { return false }
            scalars = decoded
        } else {
            if head.contains(0) { return false }
            var end = head.count
            if let bad = utf8ErrorStart(head) {
                // A multi-byte character cut by the head read is still text.
                if bad < head.count - 4 { return false }
                end = bad
            }
            scalars = Array(String(decoding: head[0..<end], as: UTF8.self).unicodeScalars)
        }
        if scalars.isEmpty { return false }
        var ok = 0
        for u in scalars {
            if PyChar.isPrintable(u) || u.value == 0x09 || u.value == 0x0A || u.value == 0x0D || u.value == 0x0C {
                ok += 1
            }
        }
        return Double(ok) >= Double(scalars.count) * 0.95
    }

    /// Strict UTF-16 after a byte order mark. Nil on a lone surrogate.
    static func utf16Scalars(_ head: [UInt8], littleEndian: Bool) -> [Unicode.Scalar]? {
        let n = head.count / 2 * 2
        var out: [Unicode.Scalar] = []
        out.reserveCapacity(n / 2)
        var i = 2
        func unit(_ at: Int) -> UInt32 {
            littleEndian
                ? UInt32(head[at]) | UInt32(head[at + 1]) << 8 : UInt32(head[at]) << 8 | UInt32(head[at + 1])
        }
        while i < n {
            let u = unit(i)
            i += 2
            if u >= 0xD800 && u <= 0xDBFF {
                if i >= n { return nil }
                let low = unit(i)
                if low < 0xDC00 || low > 0xDFFF { return nil }
                i += 2
                guard let s = Unicode.Scalar(0x10000 + ((u - 0xD800) << 10) + (low - 0xDC00)) else { return nil }
                out.append(s)
            } else if u >= 0xDC00 && u <= 0xDFFF {
                return nil
            } else if let s = Unicode.Scalar(u) {
                out.append(s)
            }
        }
        return out
    }

    /// Index of the first byte that is not part of well-formed UTF-8, or nil when all of it is.
    static func utf8ErrorStart(_ bytes: [UInt8]) -> Int? {
        bytes.withUnsafeBufferPointer { b -> Int? in
            let n = b.count
            var i = 0
            while i < n {
                let c = b[i]
                if c < 0x80 {
                    i += 1
                    continue
                }
                var need = 0
                var lo: UInt8 = 0x80
                var hi: UInt8 = 0xBF
                switch c {
                case 0xC2...0xDF: need = 1
                case 0xE0:
                    need = 2
                    lo = 0xA0
                case 0xE1...0xEC, 0xEE...0xEF: need = 2
                case 0xED:
                    need = 2
                    hi = 0x9F
                case 0xF0:
                    need = 3
                    lo = 0x90
                case 0xF1...0xF3: need = 3
                case 0xF4:
                    need = 3
                    hi = 0x8F
                default: return i
                }
                if i + need >= n { return i }
                if b[i + 1] < lo || b[i + 1] > hi { return i }
                var k = 2
                while k <= need {
                    if b[i + k] < 0x80 || b[i + k] > 0xBF { return i }
                    k += 1
                }
                i += need + 1
            }
            return nil
        }
    }

    // MARK: - Files

    static func join(_ root: String, _ rel: String) -> String {
        if root == "." || root.isEmpty { return rel }
        return root.hasSuffix("/") ? root + rel : root + "/" + rel
    }

    static func lastComponent(_ rel: String) -> String {
        guard let slash = rel.lastIndex(of: "/") else { return rel }
        return String(rel[rel.index(after: slash)...])
    }

    /// Regular files under `root`, ordered by path one component at a time, in code point order.
    /// A link to a file counts as that file. A link to a directory is not entered.
    static func walk(_ root: URL) -> [CaseFile] {
        let fm = FileManager.default
        var found: [(parts: [String], url: URL)] = []
        var stack: [(parts: [String], url: URL)] = [([], root)]
        while let (parts, dir) = stack.popLast() {
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names {
                let url = dir.appendingPathComponent(name)
                let type = (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
                if type == .typeDirectory {
                    stack.append((parts + [name], url))
                } else if type == .typeRegular {
                    found.append((parts + [name], url))
                } else if type == .typeSymbolicLink {
                    let target = url.resolvingSymlinksInPath()
                    let targetType = (try? fm.attributesOfItem(atPath: target.path))?[.type] as? FileAttributeType
                    if targetType == .typeRegular { found.append((parts + [name], url)) }
                }
            }
        }
        func before(_ a: [String], _ b: [String]) -> Bool {
            for (x, y) in zip(a, b) where x != y {
                return x.unicodeScalars.lexicographicallyPrecedes(y.unicodeScalars)
            }
            return a.count < b.count
        }
        found.sort { before($0.parts, $1.parts) }
        return found.map { CaseFile(url: $0.url, rel: $0.parts.joined(separator: "/")) }
    }

    static func pooled<T>(_ body: () throws -> T) rethrows -> T {
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: body)
        #else
        return try body()
        #endif
    }

    static func fileSize(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        return (attributes[.size] as? NSNumber)?.intValue ?? 0
    }

    static func readHead(_ url: URL, _ count: Int) throws -> [UInt8] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try pooled { [UInt8](try handle.read(upToCount: count) ?? Data()) }
    }

    /// The first `cap` bytes of the file and its full size.
    static func readCapped(_ url: URL, _ cap: Int) throws -> (data: [UInt8], size: Int) {
        let size = try fileSize(url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data: [UInt8] = try pooled {
            if size > cap { return [UInt8](try handle.read(upToCount: cap) ?? Data()) }
            return [UInt8](try handle.readToEnd() ?? Data())
        }
        return (data, max(size, data.count))
    }

    /// SHA-256 of the file, read a block at a time. Nil when the run is cancelled.
    static func digest(_ url: URL, _ control: RunControl) throws -> String? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var sha = SHA256()
        while true {
            if control.isCancelled() { return nil }
            let got: [UInt8] = try pooled { [UInt8](try handle.read(upToCount: block) ?? Data()) }
            if got.isEmpty { break }
            sha.update(got)
        }
        return sha.finalize().hexString()
    }

    /// A file error named and worded as the reference reports it.
    static func osError(_ error: Error, path: String) -> (type: String, text: String) {
        let ns = error as NSError
        var code: Int?
        if ns.domain == NSPOSIXErrorDomain {
            code = ns.code
        } else if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError, under.domain == NSPOSIXErrorDomain {
            code = under.code
        } else if ns.domain == NSCocoaErrorDomain {
            switch ns.code {
            case 4, 260: code = 2
            case 257: code = 13
            default: code = nil
            }
        }
        guard let code else { return ("OSError", ns.localizedDescription) }
        let type: String
        switch code {
        case 1, 13: type = "PermissionError"
        case 2: type = "FileNotFoundError"
        case 20: type = "NotADirectoryError"
        case 21: type = "IsADirectoryError"
        default: type = "OSError"
        }
        let text = String(cString: strerror(Int32(code)))
        return (type, "[Errno \(code)] \(text): \(PyRepr.string(path))")
    }
}
