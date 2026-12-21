/// What the PDF extractor hands back to the hunt pipeline.
public struct PDFPassResult {
    public var findings: [HuntFinding] = []
    public var notes: [String] = []
    public var artifacts: [String] = []
    /// Embedded payloads to hunt as children: (label, bytes).
    public var recurse: [(label: String, data: [UInt8])] = []

    public init() {}
}

/// PDF extractor. Port of `veilscan.hunt.pdf`.
public enum PDFHunt {
    /// Python frame depth of `pdf_pass` when the reference runs as `python -m veilscan hunt`.
    ///
    /// The reference parser is recursive and gives up on a value nested past Python's
    /// recursion limit, so where it stops depends on how deep the caller already is. The port
    /// parses without recursion and applies the same limit from this depth.
    public static let defaultReferenceDepth = 17

    /// `pdf_pass`. Inflate work is charged to `HuntBudget.current`.
    public static func run(_ data: [UInt8], flags: FlagPattern, stopOnFlag: Bool = false) -> PDFPassResult {
        run(data, flags: flags, stopOnFlag: stopOnFlag, referenceDepth: defaultReferenceDepth)
    }

    /// `pdf_stream_spans`: byte ranges of stream payloads, so carving does not treat them as files.
    public static func streamSpans(_ data: [UInt8]) -> [(Int, Int)] {
        streamSpans(data, referenceDepth: defaultReferenceDepth)
    }

    /// `pdf_stream_spans` with the recursion limit placed for a caller at `referenceDepth`.
    public static func streamSpans(_ data: [UInt8], referenceDepth: Int) -> [(Int, Int)] {
        if !data.starts(withBytes: header) { return [] }
        let document = PDFDocument(data, passDepth: referenceDepth)
        guard let parsed = try? document.parseObjects() else { return [] }
        return parsed.spans
    }

    private static let header = Array("%PDF-".utf8)
    private static let mode3 = Array("3 Tr".utf8)
    private static let showLower = Array("Tj".utf8)
    private static let showUpper = Array("TJ".utf8)
    private static let jpegStart: [UInt8] = [0xFF, 0xD8]

    /// `pdf_pass` with the recursion limit placed for a caller at `referenceDepth`.
    public static func run(
        _ data: [UInt8], flags: FlagPattern, stopOnFlag: Bool = false, referenceDepth: Int
    ) -> PDFPassResult {
        var out = PDFPassResult()
        if !data.starts(withBytes: header) {
            out.notes.append("Not a PDF header.")
            return out
        }
        let document = PDFDocument(data, passDepth: referenceDepth)
        var objects: [PDFObject] = []
        var spanList: [(Int, Int)] = []
        var notes: [String] = []
        do {
            (objects, spanList, notes) = try document.parseObjects()
        } catch {
            let name = (error as? PDFPyError)?.rawValue ?? "ValueError"
            out.notes.append("pdf parse failed: \(name)")
        }
        let expanded = document.expandObjectStreams(objects)
        objects = expanded.objects
        notes.append(contentsOf: expanded.notes)
        out.notes.append(contentsOf: notes)
        let index = PDFObjectIndex(objects)
        let spans = PDFSpanSet(spanList)

        let (trailers, freeNumbers, xrefCount, xrefNotes) = document.trailersAndFree(spans, objects)
        out.notes.append(contentsOf: xrefNotes)
        let encrypted = trailers.contains { $0.has(PDFKey.encrypt) }
        let version = PDFContent.version(data)
        let eofCount = PDFContent.eofCount(data)
        var orphanCount = 0
        var imageCount = 0
        var imageSkipCount = 0
        var embedCount = 0
        var jsCount = 0
        var uriCount = 0
        var aaCount = 0
        var openCount = 0
        var xmpCount = 0
        var seenText = Set<[UInt8]>()
        var findings: [HuntFinding] = []

        func add(_ method: String, _ evidence: String, _ text: String?, offset: Int? = nil, confidence: Double = 0.9) {
            let hits = flags.findFlags(text ?? "")
            var clip: String?
            if let text, !text.isEmpty {
                clip = text.pyLen <= 1500 ? text : text.pyPrefix(1499) + "..."
            }
            var extra = JSONObject()
            if !hits.isEmpty { extra["flags"] = .array(hits.map { .string($0) }) }
            findings.append(
                HuntFinding(
                    family: "pdf", method: method, confidence: hits.isEmpty ? confidence : 0.99,
                    evidence: evidence.pyPrefix(500), text: clip, artifactName: nil, offset: offset,
                    flagHit: !hits.isEmpty, extra: extra))
        }

        /// `find_flags(bytes.decode("latin-1"))` without building the text when no flag can be in it.
        func latin1Flags(_ bytes: [UInt8]) -> [String] {
            if flags.isDefault && !flags.mayHoldFlag(bytes) { return [] }
            return flags.findFlags(bytes.latin1String())
        }

        if case .ref(let infoNumber, _)? = trailers.last?[PDFKey.info],
            let at = index.latest(infoNumber), !freeNumbers.contains(infoNumber)
        {
            let strings = PDFContent.dictStrings(objects[at].value)
            if !strings.isEmpty {
                add(
                    "info", "trailer Info object \(infoNumber)", strings.joined(separator: "\n"),
                    offset: objects[at].offset)
            }
        }

        for number in index.order {
            guard let group = index.groups[number], group.count >= 2 else { continue }
            for at in group[0..<(group.count - 1)] {
                let old = objects[at]
                orphanCount += 1
                let strings = PDFContent.dictStrings(old.value)
                let decoded = document.decoded(old)
                let joined = strings.joined(separator: "\n")
                if strings.isEmpty {
                    let blob = decoded ?? []
                    // The probe is a line break plus the stream text, and no flag pattern
                    // matches across a line break unless a custom one asks to.
                    let hit: Bool
                    if flags.isDefault {
                        hit = !latin1Flags(blob).isEmpty
                    } else {
                        hit = !flags.findFlags("\n" + blob.latin1String()).isEmpty
                    }
                    if !hit {
                        add(
                            "superseded",
                            "object \(number) at \(old.offset) replaced by a later revision (\(blob.count) stream bytes)",
                            nil, offset: old.offset, confidence: 0.8)
                        continue
                    }
                    add(
                        "superseded", "object \(number) at \(old.offset) replaced by a later revision",
                        blob.latin1String(), offset: old.offset)
                    continue
                }
                add(
                    "superseded", "object \(number) at \(old.offset) replaced by a later revision", joined,
                    offset: old.offset)
            }
        }

        /// `_resolve_text`
        func resolveText(_ value: PDFValue, _ depth: Int) -> [String] {
            if depth > 4 { return [] }
            switch value {
            case .string(let raw):
                return [PDFText.decode(raw)]
            case .ref(let number, _):
                guard let at = index.latest(number) else { return [] }
                let target = objects[at]
                if target.stream != nil, case .dict = target.value {
                    guard let decoded = document.decoded(target), !decoded.isEmpty else { return [] }
                    return [decoded.latin1String()]
                }
                return resolveText(target.value, depth + 1)
            default:
                return []
            }
        }

        var jsSeen = Set<[UInt8]>()
        var uriSeen = Set<[UInt8]>()
        let scriptKeys: [(key: [UInt8], label: String)] = [(PDFKey.js, "/JS"), (PDFKey.javaScript, "/JavaScript")]
        for object in objects {
            PDFContent.walk(object.value) { dict in
                if dict.has(PDFKey.aa) { aaCount += 1 }
                if dict.has(PDFKey.openAction) { openCount += 1 }
                for (key, label) in scriptKeys {
                    guard let value = dict[key] else { continue }
                    for text in resolveText(value, 0) {
                        if text.isEmpty || jsSeen.contains(text.pyKey) { continue }
                        jsSeen.insert(text.pyKey)
                        jsCount += 1
                        add("javascript", label, text, offset: object.offset)
                    }
                }
                guard case .name(let action)? = dict[PDFKey.s] else { return }
                if action == PDFName.uri, case .string(let raw)? = dict[PDFKey.uri] {
                    let uri = PDFText.decode(raw).pyStrip()
                    if !uri.isEmpty && !uriSeen.contains(uri.pyKey) {
                        uriSeen.insert(uri.pyKey)
                        uriCount += 1
                        add("uri", "URI action", uri, offset: object.offset, confidence: 0.75)
                    }
                }
                if action == PDFName.launch {
                    let target = PDFContent.dictStrings(.dict(dict))
                    if !target.isEmpty {
                        add(
                            "launch", "Launch action", target.joined(separator: "\n"), offset: object.offset,
                            confidence: 0.85)
                    }
                }
            }
        }

        var contentIDs = Set<PDFInt>()
        for object in objects {
            PDFContent.collectContents(object.value, into: &contentIDs)
        }
        var invisible: [String] = []
        var white: [String] = []
        var whiteRoom = PDFContent.maxWhiteRead
        var whiteNoted = false
        for object in objects {
            guard object.stream != nil, case .dict(let dict) = object.value else { continue }
            if dict[PDFKey.subtype]?.isName(PDFName.image) ?? false { continue }
            guard let decoded = document.decoded(object), !decoded.isEmpty else { continue }
            let isContent = contentIDs.contains(object.num)
            if !isContent && decoded.find(mode3) < 0 { continue }
            for text in PDFContent.invisibleStrings(decoded, passDepth: referenceDepth) {
                if !text.isEmpty && !seenText.contains(text.pyKey) {
                    seenText.insert(text.pyKey)
                    invisible.append(text)
                }
            }
            if isContent && (decoded.find(showLower) >= 0 || decoded.find(showUpper) >= 0) {
                let budget = HuntBudget.current
                if whiteRoom <= 0 || budget.expired() {
                    if !whiteNoted {
                        whiteNoted = true
                        let why =
                            budget.expired() ? "time budget" : "read cap \(PDFContent.maxWhiteRead) bytes per file"
                        budget.skip("PDF white-fill text in the remaining page streams", why)
                    }
                    continue
                }
                let piece = decoded.count <= whiteRoom ? decoded : Array(decoded[0..<whiteRoom])
                whiteRoom -= piece.count
                // pdf_pass -> _white_text
                let text = (try? PDFContent.whiteText(piece, depth: referenceDepth + 1)) ?? ""
                if text.pyStrip().pyLen >= 4 && !seenText.contains(text.pyKey) {
                    seenText.insert(text.pyKey)
                    white.append(text)
                }
            }
        }
        for text in invisible {
            add("invisible-text", "text rendering mode 3", text, confidence: 0.97)
        }
        for text in white {
            add("white-text", "text drawn with a white fill, joined in drawing order", text, confidence: 0.6)
        }

        for (name, payload, offset) in PDFImages.embeddedPayloads(document, objects) {
            embedCount += 1
            let asText = payload.utf8String()
            var shown: String?
            if let asText, !asText.isEmpty, asText.pyLen <= 4000 { shown = asText }
            add("embedded-file", name, shown, offset: offset)
            if asText == nil || payload.isEmpty {
                let hits = latin1Flags(payload)
                if !hits.isEmpty {
                    add("embedded-file", name, hits.joined(separator: "\n"), offset: offset)
                }
            }
            if PDFImages.recurseKind(payload) {
                out.recurse.append((label: "pdf:embed:\(name)", data: payload))
            }
        }

        for object in objects {
            guard object.stream != nil, case .dict(let dict) = object.value else { continue }
            guard dict[PDFKey.subtype]?.isName(PDFName.image) ?? false else { continue }
            imageCount += 1
            guard let decoded = document.decoded(object), !decoded.isEmpty else {
                imageSkipCount += 1
                continue
            }
            if PDFFilters.names(dict).contains(PDFName.dctDecode) && decoded.starts(withBytes: jpegStart) {
                add("image", "DCT image object \(object.num)", nil, offset: object.offset, confidence: 0.7)
                out.recurse.append((label: "pdf:image:\(object.num)", data: decoded))
                continue
            }
            guard let png = PDFImages.imagePNG(dict, decoded, index, objects) else {
                imageSkipCount += 1
                continue
            }
            add("image", "image object \(object.num)", nil, offset: object.offset, confidence: 0.7)
            out.recurse.append((label: "pdf:image:\(object.num)", data: png))
        }

        for object in objects {
            guard object.stream != nil, case .dict(let dict) = object.value else { continue }
            let isMetadata = dict[PDFKey.type]?.isName(PDFName.metadata) ?? false
            let isXML = dict[PDFKey.subtype]?.isName(PDFName.xml) ?? false
            if !(isMetadata || isXML) { continue }
            xmpCount += 1
            guard let decoded = document.decoded(object), !decoded.isEmpty else { continue }
            // A flag is ASCII, so invalid UTF-8 replaced with U+FFFD cannot create or hide the
            // bytes the default pattern needs.
            if flags.isDefault && !flags.mayHoldFlag(decoded) { continue }
            let text = decoded.utf8Lossy()
            if !flags.findFlags(text).isEmpty {
                add("xmp", "metadata object \(object.num)", text, offset: object.offset)
            }
        }

        for (offset, text) in PDFContent.comments(data, spans) {
            if seenText.contains(text.pyKey) { continue }
            seenText.insert(text.pyKey)
            add("comment", "comment at \(offset)", text, offset: offset, confidence: 0.85)
        }

        let trail = PDFContent.trailing(data)
        if !trail.isEmpty {
            var text = trail.utf8String()
            if text == nil && trail.count <= 4000 { text = trail.latin1String() }
            add("trailing", "\(trail.count) bytes after %%EOF", text, offset: PDFContent.lastEOF(data) + 5)
            if PDFImages.recurseKind(trail) {
                out.recurse.append((label: "pdf:trailing", data: trail))
            }
        }

        if encrypted {
            out.notes.append("PDF /Encrypt is set. Stream decode may be incomplete.")
        }
        if imageSkipCount > 0 {
            out.notes.append(
                "\(imageSkipCount) image streams were not bit-walked (filter, predictor, or colorspace).")
        }
        if objects.isEmpty {
            out.notes.append("No PDF objects parsed.")
        }

        let evidence =
            "PDF-\(version) generations=\(eofCount) objects=\(objects.count) "
            + "images=\(imageCount) embed=\(embedCount) js=\(jsCount) uri=\(uriCount) "
            + "aa=\(aaCount) openaction=\(openCount) xmp=\(xmpCount) "
            + "superseded=\(orphanCount) encrypted=\(encrypted ? 1 : 0) trail=\(trail.count) "
            + "objstm=\(expanded.count) xrefstream=\(xrefCount)"
        findings.insert(
            HuntFinding(
                family: "pdf", method: "structure", confidence: objects.isEmpty ? 0.4 : 0.99, evidence: evidence,
                flagHit: false),
            at: 0)
        if stopOnFlag, let hit = findings.firstIndex(where: { $0.flagHit }) {
            findings.removeSubrange((hit + 1)...)
            out.recurse = []
        }
        out.findings = findings
        return out
    }
}
