/// Pixel passes: palette index LSB, zsteg-class walks, bit-plane QR.
/// Port of `veilscan.hunt.passes.pixels`.
///
/// The reference also has a pass that renders a sheet of bit planes into the output
/// directory. Nothing is written here, so that pass has nothing to do and is not listed.
public enum PixelPasses {
    /// "unknown" stays in: the decoder reads formats that the kind sniffer has no name for.
    static let kinds: Set<String> = HuntKinds.image.union(["unknown"])

    public static let all: [HuntPass] = [
        HuntPass(name: "palette", kinds: kinds, order: 72, pixel: true, run: palette),
        HuntPass(name: "zsteg", kinds: kinds, order: 74, pixel: true, run: zsteg),
        HuntPass(name: "qr", kinds: kinds, order: 76, pixel: true, run: qr),
    ]

    static func palette(_ ctx: HuntContext) {
        guard let index = ctx.pixels().index else { return }
        Palette.forEachFinding(index, pattern: ctx.cre, deep: ctx.deep, stopOnFlag: ctx.stopOnFlag) { finding in
            ctx.emit(finding)
            return !ctx.done()
        }
    }

    static func zsteg(_ ctx: HuntContext) {
        let (index, rgba) = ctx.pixels()
        guard let rgba, index == nil, Container.lsbSafeKind(ctx.kind), ctx.lossless else { return }
        Zsteg.forEachFinding(rgba, pattern: ctx.cre, deep: ctx.deep, stopOnFlag: ctx.stopOnFlag) { finding in
            ctx.emit(finding)
            return !ctx.done()
        }
        guard !ctx.done(), let hit = HideMessage.read(raster: rgba, passphrase: ctx.shared.passphrase) else { return }
        if let text = hit.text, !text.isEmpty {
            if ctx.result.findings.contains(where: { $0.text == text }) { return }
            ctx.emit(
                HuntFinding(
                    family: "lsb",
                    method: hit.layout,
                    confidence: 0.99,
                    evidence: hit.sealed ? "sealed LSB message opened with the passphrase" : "LSB message hidden in the pixels",
                    text: text,
                    offset: 0,
                    length: hit.covered
                ))
        } else if hit.sealed {
            ctx.note(hit.rejected ? HideMessage.rejectedNote : HideMessage.sealedNote)
        }
    }

    static func qr(_ ctx: HuntContext) {
        let (index, rgba) = ctx.pixels()
        guard let rgba else { return }
        // A lossy decode keeps no bit-plane payload, and its block patterns make
        // every plane look structured. Default depth reads only the picture.
        let lossy =
            !ctx.lossless || ctx.kind == "jpeg"
            || (ctx.kind == "webp" && ctx.data.find(Array("VP8L".utf8), from: 0, to: min(64, ctx.data.count)) < 0)
        let planes = ctx.deep || !lossy
        if !planes && !ctx.pixelsOnly {
            ctx.note("Bit-plane QR is not run on lossy pixels at default depth. --deep runs it.")
        }
        let findings = HuntBitplanes.qrFindings(
            rgba: rgba, pattern: ctx.cre, deep: ctx.deep, planes: planes,
            onCap: {
                ctx.budget.skip(
                    "bit-plane QR sweep",
                    "detector area cap at default depth; --deep runs every plane at full size")
            },
            expired: { ctx.budget.expired() },
            index: index)
        for finding in findings {
            ctx.emit(finding)
            if ctx.done() { return }
        }
    }
}
