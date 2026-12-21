/// Hunt driver: sniff the kind and run the registered passes in order under a budget.
/// Port of `veilscan.hunt.pipeline` with no output directory.
public struct HuntOptions: Sendable {
    /// Override of the flag pattern. Nil or empty keeps the default.
    public var flagPattern: String?
    /// Stop at the first flag.
    public var stopOnFlag: Bool
    /// Wider bit walks: zsteg 0-7, WAV and decoded PCM sample bits 0-2.
    public var deep: Bool
    /// Wall budget per file in milliseconds. Nil keeps the default.
    public var wallMs: Int?
    /// Largest declared image, in pixels, that gets the pixel passes. Nil keeps the default.
    public var maxPixels: Int?
    /// Lift every cap. Only for a file you trust.
    public var noBudget: Bool
    /// Passwords tried on encrypted zip members, in order. See `HuntArchives.passwords(fromWordlist:)`.
    public var wordlist: [[UInt8]]?
    /// Cancellation and progress. Each pass reports its name as it starts.
    public var control: RunControl
    public var passphrase: String?

    public init(
        flagPattern: String? = nil, stopOnFlag: Bool = false, deep: Bool = false, wallMs: Int? = nil,
        maxPixels: Int? = nil, noBudget: Bool = false, wordlist: [[UInt8]]? = nil, control: RunControl = .none,
        passphrase: String? = nil
    ) {
        self.flagPattern = flagPattern
        self.stopOnFlag = stopOnFlag
        self.deep = deep
        self.wallMs = wallMs
        self.maxPixels = maxPixels
        self.noBudget = noBudget
        self.wordlist = wordlist
        self.control = control
        self.passphrase = passphrase
    }
}

public enum HuntError: Error, CustomStringConvertible {
    /// An option value the reference command line rejects. The text is the reference message.
    case badParameter(String)
    /// A flag pattern that does not compile.
    case badFlagPattern(String)

    public var description: String {
        switch self {
        case .badParameter(let text): return text
        case .badFlagPattern(let text): return "bad flag pattern: \(text)"
        }
    }
}

public enum Hunt {
    static let audioKinds: Set<String> = ["wav", "mp3", "flac"]

    /// The budget the reference command line builds from `--budget-ms`, `--max-pixels`, and `--no-budget`.
    public static func budget(wallMs: Int?, maxPixels: Int?, noBudget: Bool) throws -> HuntBudget {
        if noBudget {
            if wallMs != nil || maxPixels != nil {
                throw HuntError.badParameter("--no-budget cannot be combined with --budget-ms or --max-pixels")
            }
            return HuntBudget.unlimited()
        }
        if let wallMs, wallMs <= 0 { throw HuntError.badParameter("--budget-ms must be positive") }
        if let maxPixels, maxPixels <= 0 { throw HuntError.badParameter("--max-pixels must be positive") }
        return HuntBudget.load(wallMs: wallMs, maxPixels: maxPixels)
    }

    static func compile(_ pattern: String?) throws -> FlagPattern {
        do {
            return try FlagPattern.compile(pattern)
        } catch {
            throw HuntError.badFlagPattern(pattern ?? "")
        }
    }

    /// `hunt_bytes` / `hunt_path` with no output directory. `path` is only a label for the report.
    ///
    /// Input past the read cap of the budget is not hunted: the report covers the first
    /// `max_input_bytes` bytes and names the cut as a skip.
    public static func run(data: [UInt8], path: String?, options: HuntOptions = HuntOptions()) throws -> HuntResult {
        let budget = try budget(wallMs: options.wallMs, maxPixels: options.maxPixels, noBudget: options.noBudget)
        let cre = try compile(options.flagPattern)
        return run(
            data: data, path: path, budget: budget, cre: cre, flagPattern: options.flagPattern,
            stopOnFlag: options.stopOnFlag, deep: options.deep, wordlist: options.wordlist, control: options.control,
            passphrase: options.passphrase)
    }

    static func run(
        data: [UInt8], path: String?, budget: HuntBudget, cre: FlagPattern, flagPattern: String?, stopOnFlag: Bool,
        deep: Bool, wordlist: [[UInt8]]?, control: RunControl, fullSize: Int? = nil,
        referenceDepth: Int = HuntContext.topReferenceDepth, passphrase: String? = nil
    ) -> HuntResult {
        budget.restart()
        budget.control = control
        var data = data
        var inputCut = fullSize.flatMap { $0 > data.count ? $0 : nil }
        if data.count > budget.maxInputBytes {
            inputCut = fullSize ?? data.count
            data = data.slice(0, budget.maxInputBytes)
        }
        let kind = Container.sniffKind(data)
        var result = HuntResult()
        result.path = path
        result.sha256 = SHA256.hex(data)
        result.kind = kind
        result.size = data.count
        if let inputCut {
            budget.skip("input tail", "file is \(inputCut) bytes, read cap \(budget.maxInputBytes)")
        }

        let shared = HuntShared(
            result: result, budget: budget, cre: cre, flagRe: flagPattern, stopOnFlag: stopOnFlag, deep: deep,
            wordlist: wordlist, control: control, passphrase: passphrase, runChild: runPasses)
        let ctx = HuntContext(
            data: data, kind: kind, source: path, depth: 0, shared: shared, referenceDepth: referenceDepth)

        HuntBudget.use(budget) { runPasses(ctx) }

        let stopped = stopOnFlag && !shared.flags.isEmpty
        if !stopped && !budget.expired() && shared.result.hits().isEmpty && shared.flags.isEmpty {
            if audioKinds.contains(kind) {
                shared.result.notes.append("No metadata flag, PCM LSB flag, spectrogram tone/QR/OCR, or FLAG{}.")
            } else if kind == "pdf" {
                // The PDF pass says what it found.
            } else if HuntKinds.archive.contains(kind) {
                shared.result.notes.append("No flag or nested payload in the archive members.")
            } else {
                shared.result.notes.append("No container text, trailing payload, LSB bitstream, or FLAG{} found.")
                shared.result.notes.append(
                    "Encrypted stego and keyed JPEG tools need a later hunt phase or --wordlist adapter.")
            }
        }
        return finish(shared)
    }

    static func runPasses(_ ctx: HuntContext) {
        let passes = HuntPasses.passes(for: ctx.kind)
        let control = ctx.shared.control
        for (i, pass) in passes.enumerated() {
            if ctx.done() { return }
            if ctx.pixelsOnly && !pass.pixel { continue }
            control.progress(pass.name, ctx.depth == 0 ? Double(i) / Double(passes.count) : nil)
            pass.run(ctx)
        }
    }

    static func finish(_ shared: HuntShared) -> HuntResult {
        let budget = shared.budget
        var result = shared.result
        result.flags = shared.flags
        for note in budget.notes() where !result.notes.contains(note) {
            result.notes.append(note)
        }
        result.complete = budget.complete
        result.elapsedMs = budget.elapsedMs()
        result.budget = budget.toJSON()
        return result
    }
}
