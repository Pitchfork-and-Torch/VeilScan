/// Container text, carve, strings, and raw flag harvest. Every kind gets these.
/// Port of `veilscan.hunt.passes.core`.
public enum CorePasses {
    static let maxStringLadders = 64

    public static let all: [HuntPass] = [
        HuntPass(name: "jpeg-notes", kinds: ["jpeg"], order: 5, run: jpegNotes),
        HuntPass(name: "chunks", kinds: HuntPass.any, order: 10, run: chunks),
        HuntPass(name: "carve", kinds: HuntPass.any, order: 20, run: carve),
        HuntPass(name: "tar", kinds: ["tar"], order: 22, run: tar),
        HuntPass(name: "strings", kinds: HuntPass.any, order: 30, run: strings),
        HuntPass(name: "raw-flags", kinds: HuntPass.any, order: 40, run: rawFlags),
    ]

    static func jpegNotes(_ ctx: HuntContext) {
        ctx.note("F5/nsF5 payload extract is not implemented.")
    }

    static func chunks(_ ctx: HuntContext) {
        for ch in HuntChunks.extractChunks(ctx.data) {
            let hits = ctx.cre.findFlags(ch.text)
            var extra = JSONObject()
            if !ch.key.isEmpty { extra["key"] = .string(ch.key) }
            if ch.standard { extra["standard"] = .bool(true) }
            ctx.emit(
                HuntFinding(
                    family: ch.family,
                    method: ch.method,
                    confidence: hits.isEmpty ? 0.80 : 0.95,
                    evidence: ch.extra.isEmpty ? ch.key : ch.extra,
                    text: ch.text,
                    offset: ch.offset,
                    length: ch.text.pyLen,
                    flagHit: !hits.isEmpty,
                    extra: extra
                ),
                flags: hits
            )
            if ctx.done() { return }
        }
        if ctx.done() { return }
        guard let hit = HideMessage.read(data: ctx.data, passphrase: ctx.shared.passphrase) else { return }
        if let text = hit.text, !text.isEmpty {
            if ctx.result.findings.contains(where: { $0.text == text }) { return }
            ctx.emit(
                HuntFinding(
                    family: "container",
                    method: hit.layout,
                    confidence: 0.99,
                    evidence: hit.sealed ? "sealed message opened with the passphrase" : "message hidden in the file",
                    text: text,
                    offset: hit.offset,
                    length: hit.length
                ))
        } else if hit.sealed {
            ctx.note(hit.rejected ? HideMessage.rejectedNote : HideMessage.sealedNote)
        }
    }

    static func memberText(_ raw: [UInt8]) -> String? {
        let text: String
        if let utf8 = raw.utf8String() {
            text = utf8
        } else if raw.count <= 8192 {
            text = raw.latin1String()
        } else {
            return nil
        }
        return !text.isEmpty && text.pyLen <= 4096 ? text : nil
    }

    /// One archive member: a finding, the decode ladder, and a nested hunt.
    static func reportMember(
        _ ctx: HuntContext, family: String, method: String, name: String, raw: [UInt8], evidence: String,
        label: String, parent: String?, own: Bool, recurse: Bool = true
    ) {
        ctx.referenceFrames += 1
        defer { ctx.referenceFrames -= 1 }
        let innerHits = ctx.cre.findFlags(bytes: raw)
        var extra = JSONObject()
        extra["member"] = .string(name)
        if own { extra["standard"] = .bool(true) }
        let fid = ctx.emit(
            HuntFinding(
                family: family,
                method: method,
                confidence: innerHits.isEmpty ? 0.90 : 0.99,
                evidence: evidence,
                text: memberText(raw),
                flagHit: !innerHits.isEmpty,
                extra: extra
            ),
            parent: parent,
            flags: innerHits,
            ladder: false
        )
        if !innerHits.isEmpty { return }
        if recurse && ctx.child(raw, label: label, parent: fid) { return }
        ctx.ladderBlob(raw, parent: fid, origin: "\(family)/\(method):\(name)")
    }

    static func carve(_ ctx: HuntContext) {
        let data = ctx.data
        var ignoreSpans = ctx.ignoreSpans
        if ctx.kind == "pdf" {
            ignoreSpans.append(contentsOf: PDFHunt.streamSpans(data, referenceDepth: ctx.referenceDepth + 1))
        } else if ctx.kind == "tar" {
            // Tar stores members as they are. The tar pass reports each one.
            ignoreSpans.append((0, data.count))
        }

        for hit in HuntCarve.carve(data, ignoreSpans: ignoreSpans, wordlist: ctx.wordlist) {
            let blobFlags = ctx.cre.findFlags(bytes: hit.payload)
            // The file's own archive header is the carrier, not hidden content.
            let own = hit.offset == 0 && HuntKinds.archive.contains(ctx.kind) && hit.kind == ctx.kind
            var extra = JSONObject()
            if own { extra["standard"] = .bool(true) }
            let fid = ctx.emit(
                HuntFinding(
                    family: "carve",
                    method: hit.kind,
                    confidence: !hit.innerFiles.isEmpty || !blobFlags.isEmpty ? 0.97 : 0.85,
                    evidence: hit.note,
                    offset: hit.offset,
                    length: hit.length,
                    flagHit: !blobFlags.isEmpty,
                    extra: extra
                ),
                flags: blobFlags
            )
            for text in hit.memberNotes { ctx.note(text) }
            let stream = HuntCarve.streamKinds.contains(hit.kind)
            let memberMethod = stream ? "\(hit.kind)-member" : "zip-member"
            let prefix = stream ? hit.kind : "zip"
            for (name, raw) in hit.innerFiles {
                reportMember(
                    ctx,
                    family: "carve",
                    method: memberMethod,
                    name: name,
                    raw: raw,
                    evidence: "\(name) inside \(hit.kind) @ \(hit.offset)",
                    label: "\(prefix):\(name)",
                    parent: fid,
                    own: own
                )
                if ctx.done() { return }
            }
            if hit.kind == "trailing" && blobFlags.isEmpty {
                if !ctx.child(hit.payload, label: "trailing@\(hit.offset)", parent: fid) {
                    ctx.ladderBlob(hit.payload, parent: fid, origin: "carve/trailing@\(hit.offset)")
                }
            }
            if ctx.done() { return }
        }
    }

    static func tar(_ ctx: HuntContext) {
        let members = HuntArchives.expand(ctx.data, kind: "tar", budget: ctx.budget)
        if members.isEmpty { return }
        let fid = ctx.emit(
            HuntFinding(
                family: "archive",
                method: "tar",
                confidence: 0.85,
                evidence: "tar with \(members.count) file members",
                offset: 0,
                length: ctx.data.count
            ))
        for member in members {
            if let note = member.note, !note.isEmpty { ctx.note(note) }
            reportMember(
                ctx,
                family: "archive",
                method: "tar-member",
                name: member.name,
                raw: member.data,
                evidence: "\(member.name) inside tar",
                label: "tar:\(member.name)",
                parent: fid,
                own: true
            )
            if ctx.done() { return }
        }
    }

    static func strings(_ ctx: HuntContext) {
        var ladders = 0
        for s in HuntStrings.extractStrings(ctx.data) {
            let hits = ctx.cre.findFlags(s)
            if !hits.isEmpty {
                ctx.emit(
                    HuntFinding(
                        family: "strings",
                        method: "ascii-run",
                        confidence: 0.92,
                        evidence: "printable run on raw bytes",
                        text: s,
                        flagHit: true
                    ),
                    flags: hits
                )
                if ctx.done() { return }
            } else if ladders < maxStringLadders && HuntTransforms.encodedShape(s) {
                // A run that is wholly base64, base32, or hex. Decoded, and
                // reported only when a flag comes out.
                ladders += 1
                ctx.ladderText(s, parent: nil, origin: "strings/ascii-run")
            }
        }
    }

    static func rawFlags(_ ctx: HuntContext) {
        ctx.addFlags(ctx.cre.findFlags(bytes: ctx.data))
    }
}
