/// Per-kind extractors: PDF, audio, and JPEG coefficient payloads.
/// Port of `veilscan.hunt.passes.extract`.
public enum ExtractPasses {
    public static let all: [HuntPass] = [
        HuntPass(name: "pdf", kinds: ["pdf"], order: 50, run: pdf),
        HuntPass(name: "audio", kinds: ["wav", "mp3", "flac"], order: 52, run: audio),
        HuntPass(name: "jsteg", kinds: ["jpeg"], order: 60, run: jsteg),
        HuntPass(name: "adapters", kinds: ["jpeg"], order: 62, run: adapters),
    ]

    /// Notes, artifacts, and findings of a wrapped pass. False when the hunt should stop.
    static func ingest(_ ctx: HuntContext, notes: [String], artifacts: [String], findings: [HuntFinding]) -> Bool {
        for text in notes { ctx.note(text) }
        for name in artifacts { ctx.artifact(name) }
        for finding in findings {
            ctx.emit(finding)
            if ctx.done() { return false }
        }
        return true
    }

    static func pdf(_ ctx: HuntContext) {
        let passed = PDFHunt.run(
            ctx.data, flags: ctx.cre, stopOnFlag: ctx.stopOnFlag, referenceDepth: ctx.referenceDepth + 1)
        if !ingest(ctx, notes: passed.notes, artifacts: passed.artifacts, findings: passed.findings) { return }
        for (label, blob) in passed.recurse {
            ctx.child(blob, label: label)
            if ctx.done() { return }
        }
    }

    static func audio(_ ctx: HuntContext) {
        let passed: AudioPassResult
        if ctx.kind == "wav" {
            passed = AudioHunt.run(ctx.data, flags: ctx.cre, deep: ctx.deep, stopOnFlag: ctx.stopOnFlag)
        } else {
            passed = AudioHunt.runCompressed(
                ctx.data, kind: ctx.kind, flags: ctx.cre, deep: ctx.deep, stopOnFlag: ctx.stopOnFlag)
        }
        _ = ingest(ctx, notes: passed.notes, artifacts: passed.artifacts, findings: passed.findings)
    }

    static func jsteg(_ ctx: HuntContext) {
        // The coefficient read allocates for the declared frame, so it obeys the
        // same gate as the pixel decode.
        if HuntImage.pixelGate(ctx.data, budget: ctx.budget) != nil { return }
        for finding in HuntJPEG.jstegFindings(ctx.data, pattern: ctx.cre, stopOnFlag: ctx.stopOnFlag) {
            ctx.emit(finding)
            if ctx.done() { return }
        }
    }

    /// The reference runs stegseek, steghide, and outguess when they are on PATH. There are no
    /// such tools here, so this is that pass on a machine without them: a note for the input
    /// file itself, and nothing for a nested JPEG.
    static func adapters(_ ctx: HuntContext) {
        if ctx.source != nil && ctx.depth == 0 {
            ctx.note("No PATH stego adapters (stegseek, steghide, outguess, jpseek).")
            if ctx.wordlist != nil { ctx.note("wordlist unused (no adapter binary)") }
        } else if ctx.wordlist != nil {
            ctx.note("wordlist unused (need a filesystem JPEG path for adapters)")
        }
    }
}
