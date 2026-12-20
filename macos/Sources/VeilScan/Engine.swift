import Foundation
import Security

/// One run of the bundled interpreter. The app and the headless checker share this path.
struct VeilRequest {
    var mode: WorkMode
    var input: URL
    var isDirectory: Bool
    var deep: Bool
    var budgetMs: Int?
    var includeText: Bool
    var tier: String
}

enum WorkMode: String, CaseIterable, Identifiable {
    case scan
    case decode
    case hunt
    case casework

    var id: String { rawValue }

    var title: String {
        switch self {
        case .scan: return "Scan"
        case .decode: return "Decode"
        case .hunt: return "Hunt"
        case .casework: return "Case"
        }
    }

    var blurb: String {
        switch self {
        case .scan:
            return "Does this image contain an invisible watermark? A folder is scanned as a batch."
        case .decode:
            return "Recover keyless plaintext from LSB, PNG text, or a JPEG comment."
        case .hunt:
            return "Extract hidden text, files, and metadata. A cap stops the work and is named."
        case .casework:
            return "Hunt every file in a folder. A single file is hunted, and the window says so."
        }
    }
}

enum ScanTier: String, CaseIterable, Identifiable {
    case all
    case fast
    case frequency

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .fast: return "Fast"
        case .frequency: return "Frequency"
        }
    }
}

enum ReportKind: String {
    case scan
    case batch
    case decode
    case hunt
    case caseReport
}

struct VeilCommand {
    var kind: ReportKind
    var arguments: [String]
    var notice: String?
}

enum CommandError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

extension VeilCommand {
    static func make(_ request: VeilRequest) throws -> VeilCommand {
        let path = request.input.path
        switch request.mode {
        case .scan:
            if request.isDirectory {
                return VeilCommand(
                    kind: .batch,
                    arguments: ["batch", path, "--json", "--tier", request.tier],
                    notice: nil
                )
            }
            return VeilCommand(
                kind: .scan,
                arguments: ["scan", path, "--json", "--tier", request.tier],
                notice: nil
            )
        case .decode:
            if request.isDirectory {
                throw CommandError.message("Decode reads one file. Drop an image, or switch to Case for a folder.")
            }
            return VeilCommand(
                kind: .decode,
                arguments: ["decode", path, "--json", "--no-report"],
                notice: nil
            )
        case .hunt:
            if request.isDirectory {
                throw CommandError.message("Hunt reads one file. Switch to Case for a folder.")
            }
            return VeilCommand(
                kind: .hunt,
                arguments: huntArguments(path: path, request: request),
                notice: nil
            )
        case .casework:
            if request.isDirectory {
                var args = ["case", path, "--json"]
                if request.deep { args.append("--deep") }
                if request.includeText { args.append("--include-text") }
                if let budget = request.budgetMs {
                    args.append("--budget-ms")
                    args.append(String(budget))
                }
                return VeilCommand(kind: .caseReport, arguments: args, notice: nil)
            }
            return VeilCommand(
                kind: .hunt,
                arguments: huntArguments(path: path, request: request),
                notice: "Case looks at a folder. This file was hunted instead."
            )
        }
    }

    private static func huntArguments(path: String, request: VeilRequest) -> [String] {
        var args = ["hunt", path, "--json", "--no-report"]
        if request.deep { args.append("--deep") }
        if let budget = request.budgetMs {
            args.append("--budget-ms")
            args.append(String(budget))
        }
        return args
    }
}

struct EngineResult {
    var stdout: String
    var stderr: String
    var exitCode: Int32
    var cancelled: Bool
}

/// Cancel handle shared by the window and the running subprocess.
final class RunControl: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var didCancel = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didCancel
    }

    func attach(_ process: Process) {
        lock.lock()
        self.process = process
        let shouldStop = didCancel
        lock.unlock()
        if shouldStop {
            process.terminate()
        }
    }

    func cancel() {
        lock.lock()
        didCancel = true
        let process = self.process
        lock.unlock()
        guard let process else { return }
        if process.isRunning {
            process.terminate()
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1) {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }
}

/// The engine has no network access because the app runs in App Sandbox without a
/// network entitlement, and a child process inherits that sandbox. This reads the
/// entitlements macOS recorded for the running app, so a build that was signed
/// without the sandbox, or with a network entitlement, does not start the engine.
enum SandboxGuard {
    private static let sandboxKey = "com.apple.security.app-sandbox"
    private static let networkKeys = [
        "com.apple.security.network.client",
        "com.apple.security.network.server",
    ]

    /// nil when the engine may start. Otherwise the reason it may not.
    static func refusal() -> String? {
        guard let task = SecTaskCreateFromSelf(nil) else {
            return "VeilScan could not read its own signature, so it refused to start a process that could use the network."
        }
        guard isTrue(sandboxKey, in: task) else {
            return "This copy of VeilScan is not running in App Sandbox, so it refused to start a process that could use the network. Build it with macos/build_app.sh, which signs the app with the sandbox entitlements."
        }
        for key in networkKeys where isTrue(key, in: task) {
            return "This copy of VeilScan is signed with \(key), so it refused to start a process that could use the network."
        }
        return nil
    }

    private static func isTrue(_ key: String, in task: SecTask) -> Bool {
        let value = SecTaskCopyValueForEntitlement(task, key as CFString, nil)
        return (value as? Bool) ?? false
    }
}

enum VeilEngine {
    private static let overrideKey = "VeilScanPythonOverride"

    static func bundledPython() -> URL? {
        let manager = FileManager.default
        let candidates: [URL] = [
            Bundle.main.resourceURL?.appendingPathComponent("python/bin/python3.12"),
            executableResourcesPython(),
        ].compactMap { $0 }
        for url in candidates {
            if manager.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    /// Used only when the copy inside the app is missing.
    static func overridePython() -> URL? {
        guard let path = UserDefaults.standard.string(forKey: overrideKey), !path.isEmpty else {
            return nil
        }
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    static func storeOverride(_ url: URL) {
        UserDefaults.standard.set(url.path, forKey: overrideKey)
    }

    static func resolvePython(explicit: String? = nil) -> URL? {
        if let bundled = bundledPython() {
            return bundled
        }
        if let explicit, FileManager.default.isExecutableFile(atPath: explicit) {
            return URL(fileURLWithPath: explicit)
        }
        return overridePython()
    }

    static func execute(
        python: URL,
        arguments: [String],
        cancel: RunControl,
        onStderrLine: @escaping @Sendable (String) -> Void
    ) -> EngineResult {
        if let refusal = SandboxGuard.refusal() {
            return EngineResult(stdout: "", stderr: refusal, exitCode: 1, cancelled: false)
        }

        let cwd: URL
        do {
            cwd = try makeWorkDirectory()
        } catch {
            return EngineResult(
                stdout: "",
                stderr: "Could not create a work folder. \(error.localizedDescription)",
                exitCode: 1,
                cancelled: false
            )
        }
        defer { try? FileManager.default.removeItem(at: cwd) }

        let process = Process()
        process.executableURL = python
        // -I ignores PYTHONPATH and user site. -B does not write bytecode into the bundle. -u streams the log.
        process.arguments = ["-I", "-B", "-u", "-m", "veilscan"] + arguments
        process.currentDirectoryURL = cwd
        process.environment = childEnvironment(cwd: cwd)
        process.qualityOfService = .userInitiated

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let stdout = LockedData()
        let stderr = LineBuffer(onLine: onStderrLine)
        let pipes = DispatchGroup()
        pipes.enter()
        pipes.enter()
        let stdoutClosed = Once()
        let stderrClosed = Once()

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stdoutClosed.run { pipes.leave() }
                return
            }
            stdout.append(chunk)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stderr.finish()
                stderrClosed.run { pipes.leave() }
                return
            }
            stderr.append(chunk)
        }

        onStderrLine("runtime \(python.path)")
        onStderrLine("scratch \(cwd.path)")
        onStderrLine("$ veilscan " + arguments.joined(separator: " "))

        cancel.attach(process)
        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            stdoutClosed.run { pipes.leave() }
            stderrClosed.run { pipes.leave() }
            return EngineResult(
                stdout: "",
                stderr: "Could not start VeilScan. \(error.localizedDescription)",
                exitCode: 1,
                cancelled: cancel.isCancelled
            )
        }

        process.waitUntilExit()
        let finished = pipes.wait(timeout: .now() + 30)
        if finished == .timedOut {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            stdoutClosed.run { pipes.leave() }
            stderrClosed.run { pipes.leave() }
            stderr.finish()
        }

        let code = process.terminationStatus
        return EngineResult(
            stdout: stdout.string(),
            stderr: stderr.string(),
            exitCode: code,
            cancelled: cancel.isCancelled
        )
    }

    private static func executableResourcesPython() -> URL? {
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        // Contents/MacOS/VeilScan -> Contents/Resources/python/bin/python3.12
        return exe
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/python/bin/python3.12")
    }

    private static let scratchFolders = ["tmp", "cache", "config", "mpl", "torch"]

    /// One folder per run, under the temporary directory macOS gives the app. In
    /// App Sandbox that directory is inside the app container. The engine's
    /// temporary files and library caches all go here, and the folder is
    /// removed when the run ends.
    private static func makeWorkDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("veilscan-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for name in scratchFolders {
            try FileManager.default.createDirectory(
                at: url.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        return url
    }

    private static func childEnvironment(cwd: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let drop = [
            "PYTHONPATH", "PYTHONHOME", "PYTHONSTARTUP", "PYTHONUSERBASE",
            "PYTHONEXECUTABLE", "VIRTUAL_ENV", "UV_PROJECT_ENVIRONMENT",
        ]
        for key in drop {
            env.removeValue(forKey: key)
        }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        env["LC_ALL"] = "en_US.UTF-8"
        let tmp = cwd.appendingPathComponent("tmp").path
        env["TMPDIR"] = tmp
        env["TEMP"] = tmp
        env["TMP"] = tmp
        env["XDG_CACHE_HOME"] = cwd.appendingPathComponent("cache").path
        env["XDG_CONFIG_HOME"] = cwd.appendingPathComponent("config").path
        env["MPLBACKEND"] = "Agg"
        env["MPLCONFIGDIR"] = cwd.appendingPathComponent("mpl").path
        env["TORCH_HOME"] = cwd.appendingPathComponent("torch").path
        env["HF_HUB_OFFLINE"] = "1"
        env["TRANSFORMERS_OFFLINE"] = "1"
        env["HF_DATASETS_OFFLINE"] = "1"
        env["PIP_DISABLE_PIP_VERSION_CHECK"] = "1"
        return env
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    func string() -> String {
        lock.lock()
        let data = self.data
        lock.unlock()
        return String(decoding: data, as: UTF8.self)
    }
}

private final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private var all = Data()
    private let onLine: @Sendable (String) -> Void

    init(onLine: @escaping @Sendable (String) -> Void) {
        self.onLine = onLine
    }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        all.append(chunk)
        pending.append(chunk)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            let piece = pending.prefix(upTo: newline)
            pending.removeSubrange(...newline)
            lines.append(Self.decode(piece))
        }
        lock.unlock()
        for line in lines where !line.isEmpty {
            onLine(line)
        }
    }

    func finish() {
        lock.lock()
        let tail = pending
        pending.removeAll()
        lock.unlock()
        if !tail.isEmpty {
            let line = Self.decode(tail)
            if !line.isEmpty {
                onLine(line)
            }
        }
    }

    func string() -> String {
        lock.lock()
        let data = all
        lock.unlock()
        return String(decoding: data, as: UTF8.self)
    }

    private static func decode(_ data: Data) -> String {
        var copy = data
        if copy.last == 0x0D {
            copy.removeLast()
        }
        return String(decoding: copy, as: UTF8.self)
    }
}
