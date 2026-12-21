/// Hunt context: what a pass sees and how it reports. Port of `veilscan.hunt.context`.
///
/// One root context per input file. A nested payload (a zip member, an EXIF thumbnail, an
/// animation frame) gets a child context that shares the root's result, flag list, budget,
/// and finding ids.
///
/// Nothing here writes a file: this is the reference behavior with no output directory.
public enum HuntKinds {
    public static let archive: Set<String> = ["zip", "gzip", "bzip2", "xz", "tar"]
    public static let image: Set<String> = ["png", "jpeg", "gif", "webp", "bmp", "tiff"]
    public static let recurse: Set<String> = image.union(["wav", "pdf", "mp3", "flac"]).union(archive)
}

/// State owned by the root and shared with every child context.
public final class HuntShared {
    public var result: HuntResult
    public let budget: HuntBudget
    public let cre: FlagPattern
    public let flagRe: String?
    public let stopOnFlag: Bool
    public let deep: Bool
    /// Passwords tried on encrypted zip members, in order.
    public let wordlist: [[UInt8]]?
    public let control: RunControl
    public let passphrase: String?
    public let runChild: (HuntContext) -> Void
    public var flags: [String] = []
    public var seenFlags = Set<String>()
    public var seenNested = Set<String>()
    public var nextId = 1
    public var ladders = 0

    public init(
        result: HuntResult, budget: HuntBudget, cre: FlagPattern, flagRe: String? = nil, stopOnFlag: Bool = false,
        deep: Bool = false, wordlist: [[UInt8]]? = nil, control: RunControl = .none, passphrase: String? = nil,
        runChild: @escaping (HuntContext) -> Void
    ) {
        self.result = result
        self.budget = budget
        self.cre = cre
        self.flagRe = flagRe
        self.stopOnFlag = stopOnFlag
        self.deep = deep
        self.wordlist = wordlist
        self.control = control
        self.passphrase = passphrase
        self.runChild = runChild
    }
}

public final class HuntContext {
    /// (palette index or nil, RGBA or nil). The index raster has one channel, the RGBA raster four.
    public typealias Pixels = (index: Raster?, rgba: Raster?)

    // Child notes that only say "nothing here". The parent already says it.
    static let quietNotes = ["No container", "No PCM", "Spectrogram still", "F5/nsF5", "Bit-plane QR is not run"]
    static let minNested = 24
    static let maxLadderText = 64 * 1024
    static let maxLadders = 400

    public let data: [UInt8]
    public let kind: String
    public let source: String?
    public let depth: Int
    public let shared: HuntShared
    public let labels: [String]
    public let parentId: String?
    public let lossless: Bool
    /// True for a child made of decoded pixels only (a frame, rebuilt rows).
    /// Only the pixel passes run on it: there are no file bytes to read.
    public let pixelsOnly: Bool
    /// Byte ranges a pass has claimed as metadata, so carving does not report them as embedded files.
    /// The reference keeps this list in `state["ignore_spans"]`.
    public var ignoreSpans: [(Int, Int)] = []
    /// Anything else one pass leaves for a later pass of the same context.
    public var state: [String: Any] = [:]

    /// Frame depth of a pass function of the input file when the reference runs as
    /// `python -m veilscan hunt`.
    public static let topReferenceDepth = PDFHunt.defaultReferenceDepth - 1

    /// Frame depth the pass functions of this context have in the reference.
    ///
    /// The PDF parser of the reference stops at Python's recursion limit, so what it reads of a
    /// deeply nested value depends on how deep its caller is. A nested hunt runs deeper than
    /// the input file does, by the frames between the two.
    public let referenceDepth: Int
    /// Reference helper frames open right now between the running pass and this context:
    /// `emit`, the decode ladder, `report_member`. A pass that reaches `child` through a helper
    /// function of its own in the reference counts that frame here while the helper runs.
    public var referenceFrames = 0

    private var loadedPixels: Pixels?

    public init(
        data: [UInt8], kind: String, source: String?, depth: Int, shared: HuntShared, labels: [String] = [],
        parentId: String? = nil, lossless: Bool = true, pixelsOnly: Bool = false, pixels: Pixels? = nil,
        referenceDepth: Int = HuntContext.topReferenceDepth
    ) {
        self.referenceDepth = referenceDepth
        self.data = data
        self.kind = kind
        self.source = source
        self.depth = depth
        self.shared = shared
        self.labels = labels
        self.parentId = parentId
        self.lossless = lossless
        self.pixelsOnly = pixelsOnly
        self.loadedPixels = pixels
    }

    // MARK: - Shared views

    public var result: HuntResult { shared.result }
    public var budget: HuntBudget { shared.budget }
    public var cre: FlagPattern { shared.cre }
    public var deep: Bool { shared.deep }
    public var wordlist: [[UInt8]]? { shared.wordlist }
    public var stopOnFlag: Bool { shared.stopOnFlag }
    public var flags: [String] { shared.flags }
    public var label: String? { labels.last }

    // MARK: - Reporting

    public func addFlags(_ hits: [String]) {
        for flag in hits where shared.seenFlags.insert(flag).inserted {
            shared.flags.append(flag)
        }
    }

    public func note(_ text: String) {
        var text = text
        if let last = labels.last {
            for quiet in HuntContext.quietNotes where text.hasPrefix(quiet) { return }
            text = "\(last): \(text)"
        }
        if !shared.result.notes.contains(text) {
            shared.result.notes.append(text)
        }
    }

    public func artifact(_ name: String) {
        if !shared.result.artifacts.contains(name) {
            shared.result.artifacts.append(name)
        }
    }

    /// True when the hunt should stop: a flag under stop-on-flag, the wall budget, or a cancelled run.
    public func done() -> Bool {
        if shared.stopOnFlag && !shared.flags.isEmpty { return true }
        if budget.expired() {
            if budget.control.isCancelled() {
                budget.skip("remaining passes", "run cancelled")
            } else {
                budget.skip("remaining passes", "wall budget \(budget.wallMs) ms")
            }
            return true
        }
        return false
    }

    /// Record a finding. Returns its id.
    ///
    /// Flags come from `flags`, else from `extra["flags"]`, else from the text.
    /// A text finding with no flag is also run through the decode ladder.
    @discardableResult
    public func emit(_ finding: HuntFinding, parent: String? = nil, flags: [String]? = nil, ladder: Bool = true)
        -> String
    {
        var finding = finding
        if let flags {
            addFlags(flags)
        } else {
            let extraFlags = (finding.extra["flags"]?.arrayValue ?? []).compactMap { $0.stringValue }
            if !extraFlags.isEmpty {
                addFlags(extraFlags)
            } else if let text = finding.text, !text.isEmpty {
                addFlags(shared.cre.findFlags(text))
            }
        }
        finding.id = "f\(shared.nextId)"
        shared.nextId += 1
        finding.parent = (parent?.isEmpty ?? true) ? parentId : parent
        finding.depth = depth
        finding.chain = labels + (finding.chain.isEmpty ? ["\(finding.family)/\(finding.method)"] : finding.chain)
        if !labels.isEmpty {
            let prefix = labels.map { "\($0): " }.joined()
            finding.evidence = (prefix + finding.evidence).pyPrefix(500)
            finding.extra["nested"] = .string(labels.joined(separator: " > "))
        }
        if finding.tier.isEmpty {
            finding.tier = HuntTiers.classify(finding)
        }
        shared.result.findings.append(finding)
        if ladder, let text = finding.text, !text.isEmpty, !finding.flagHit, finding.family != "transform" {
            referenceFrames += 1
            ladderText(text, parent: finding.id, origin: "\(finding.family)/\(finding.method)")
            referenceFrames -= 1
        }
        return finding.id
    }

    // MARK: - Layered decode

    public func ladderText(_ text: String, parent: String?, origin: String) {
        runLadder(Array(text.utf8), parent: parent, origin: origin, xor: false)
    }

    public func ladderBlob(_ raw: [UInt8], parent: String?, origin: String, xor: Bool = true) {
        runLadder(raw, parent: parent, origin: origin, xor: xor)
    }

    /// Frames from a pass function to the first pass function of a child it starts here:
    /// the open helpers, then `child`, the pass loop, and the pass.
    private var childReferenceDepth: Int { referenceDepth + referenceFrames + 3 }

    private func runLadder(_ raw: [UInt8], parent: String?, origin: String, xor: Bool) {
        // `ladder_text` or `ladder_blob`, then `_ladder`.
        referenceFrames += 2
        defer { referenceFrames -= 2 }
        if raw.isEmpty || shared.ladders >= HuntContext.maxLadders { return }
        shared.ladders += 1
        var found = HuntTransforms.ladder(raw.slice(0, HuntContext.maxLadderText), shared.cre)
        if xor {
            found.append(contentsOf: HuntTransforms.xorScan(raw, shared.cre))
        }
        for item in found {
            let steps = item.chain.joined(separator: "+")
            if !item.flags.isEmpty {
                if !item.flags.contains(where: { !shared.seenFlags.contains($0) }) { continue }
                var extra = JSONObject()
                extra["flags"] = JSONValue(item.flags)
                extra["origin"] = .string(origin)
                var finding = HuntFinding(
                    family: "transform",
                    method: steps,
                    confidence: 0.95,
                    evidence: "\(origin) decoded with \(item.chain.joined(separator: " then "))",
                    text: item.data.utf8Lossy().pyPrefix(4096),
                    flagHit: true,
                    extra: extra
                )
                finding.chain = [origin] + item.chain
                emit(finding, parent: parent, ladder: false)
            } else {
                child(item.data, label: "\(origin)|\(steps)", parent: parent)
            }
        }
    }

    // MARK: - Nested hunts

    /// Hunt a nested payload now. Returns true when it ran.
    ///
    /// A blob that already shows a plaintext flag is skipped: the caller has reported that flag.
    /// `trusted` marks a payload this hunt built itself (a frame, a rebuilt image), which skips
    /// the garbage checks.
    @discardableResult
    public func child(
        _ blob: [UInt8], label: String, parent: String? = nil, trusted: Bool = false, lossless: Bool? = nil,
        pixels: Pixels? = nil
    ) -> Bool {
        let budget = shared.budget
        if blob.count < HuntContext.minNested { return false }
        if !trusted && !shared.cre.findFlags(bytes: blob).isEmpty { return false }
        let kind = Container.sniffKind(blob)
        if !HuntKinds.recurse.contains(kind) { return false }
        if depth >= budget.maxDepth {
            budget.skip("nested \(kind) in \(label)", "depth cap \(budget.maxDepth)")
            return false
        }
        if !trusted {
            if blob.count > budget.maxInflateBytes {
                budget.skip("nested \(kind) in \(label)", "size over \(budget.maxInflateBytes) bytes")
                return false
            }
            if !HuntContext.nestedOK(blob, kind) { return false }
        }
        let digest = SHA256.hex(blob)
        if shared.seenNested.contains(digest) { return false }
        if !budget.takeChild() {
            budget.skip("nested hunts", "child cap \(budget.maxChildren)")
            return false
        }
        shared.seenNested.insert(digest)
        let ctx = HuntContext(
            data: blob,
            kind: kind,
            source: "\(source ?? "blob")!\(label)",
            depth: depth + 1,
            shared: shared,
            labels: labels + [label],
            parentId: (parent?.isEmpty ?? true) ? parentId : parent,
            lossless: lossless ?? self.lossless,
            pixels: pixels,
            referenceDepth: childReferenceDepth
        )
        shared.runChild(ctx)
        return true
    }

    /// Run the pixel passes on decoded pixels this hunt built (a frame, rebuilt rows).
    @discardableResult
    public func childPixels(
        index: Raster?, rgba: Raster?, label: String, parent: String? = nil, lossless: Bool = true
    ) -> Bool {
        let budget = shared.budget
        guard let arr = index ?? rgba, !arr.pixels.isEmpty else { return false }
        if depth >= budget.maxDepth {
            budget.skip("pixels of \(label)", "depth cap \(budget.maxDepth)")
            return false
        }
        // The reference keys on the array bytes and shape; an index plane has no channel axis.
        let shape = arr.channels == 1 ? "(\(arr.height), \(arr.width))" : "(\(arr.height), \(arr.width), \(arr.channels))"
        let digest = SHA256.hex(arr.pixels) + ":" + shape
        if shared.seenNested.contains(digest) { return false }
        if !budget.takeChild() {
            budget.skip("nested hunts", "child cap \(budget.maxChildren)")
            return false
        }
        shared.seenNested.insert(digest)
        let ctx = HuntContext(
            data: [],
            kind: "png",
            source: "\(source ?? "blob")!\(label)",
            depth: depth + 1,
            shared: shared,
            labels: labels + [label],
            parentId: (parent?.isEmpty ?? true) ? parentId : parent,
            lossless: lossless,
            pixelsOnly: true,
            pixels: (index, rgba),
            referenceDepth: childReferenceDepth
        )
        shared.runChild(ctx)
        return true
    }

    // MARK: - Pixels

    /// (palette index or nil, RGBA or nil). Decoded once, under the pixel cap.
    public func pixels() -> Pixels {
        if let loadedPixels { return loadedPixels }
        let (index, rgba, notes) = HuntImage.loadHuntImage(data, budget: budget)
        for text in notes { note(text) }
        let loaded: Pixels = (index, rgba)
        loadedPixels = loaded
        return loaded
    }

    // MARK: - Nested payload checks

    /// Reject carved garbage before a nested hunt decodes it. Port of `nested_ok`.
    public static func nestedOK(_ blob: [UInt8], _ kind: String) -> Bool {
        switch kind {
        case "wav":
            return isPCMWave(blob)
        case "pdf":
            return blob.starts(withBytes: Array("%PDF-".utf8)) && blob.contains(bytes: Array("%%EOF".utf8))
        case "flac":
            return blob.starts(withBytes: Array("fLaC".utf8)) && blob.count > 42
        case "mp3":
            return Container.looksLikeMP3(blob)
        case "png":
            return blob.find(Array("IHDR".utf8), from: 0, to: 24) >= 0 && blob.contains(bytes: Array("IEND".utf8))
        case "jpeg":
            return blob.starts(withBytes: [0xFF, 0xD8]) && blob.contains(bytes: [0xFF, 0xD9])
        default:
            break
        }
        if HuntKinds.archive.contains(kind) { return true }
        guard let size = HuntImage.declaredSize(blob), size.width > 0, size.width <= 4096, size.height > 0,
            size.height <= 4096
        else {
            return false
        }
        return (try? ImageCodec.decode(blob)) != nil
    }

    /// True when the WAV reader of the audio pass accepts the bytes: a RIFF WAVE with a PCM `fmt `
    /// chunk (8 or 16 bit, 1 or 2 channels, a positive rate) and a `data` chunk.
    static func isPCMWave(_ data: [UInt8]) -> Bool {
        let n = data.count
        if n < 12 || !data.starts(withBytes: Array("RIFF".utf8)) || !data.hasBytes(Array("WAVE".utf8), at: 8) {
            return false
        }
        var pos = 12
        var fmt: (format: Int, channels: Int, rate: Int, bits: Int)?
        var havePCM = false
        while pos + 8 <= n {
            let length = data.u32le(pos + 4)
            let start = pos + 8
            let end = start + length
            if end > n { break }
            if data.hasBytes(Array("fmt ".utf8), at: pos) && length >= 16 {
                fmt = (data.u16le(start), data.u16le(start + 2), data.u32le(start + 4), data.u16le(start + 14))
            } else if data.hasBytes(Array("data".utf8), at: pos) {
                havePCM = true
            }
            pos = end + (length & 1)
        }
        guard let fmt, havePCM else { return false }
        return fmt.format == 1 && (fmt.channels == 1 || fmt.channels == 2) && (fmt.bits == 8 || fmt.bits == 16)
            && fmt.rate > 0
    }
}
