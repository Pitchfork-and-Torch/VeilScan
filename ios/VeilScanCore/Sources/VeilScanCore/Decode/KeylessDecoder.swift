// Port of `veilscan.decode`: keyless plaintext recovery. Not a universal watermark decoder. Not a stripper.

/// Keyless plaintext decoder: container text, sequential LSB, bit-plane QR, and JSteg.
public enum KeylessDecoder {
    /// Decode a file. Never throws: an unreadable file is a result with `found == false` and a note.
    public static func decode(_ data: [UInt8], control: RunControl = .none, passphrase: String? = nil) -> DecodeResult {
        var notes: [String] = []
        let kind = Container.sniffKind(data)
        if let label = Container.huntOnlyKinds[kind] {
            notes.append("\(label) is a hunt target. Keyless image decode does not read it.")
            return DecodeResult(
                found: false, family: "none", text: nil, layout: nil, confidence: 0.0, notes: notes, kind: kind)
        }
        if kind == "unknown" { notes.append("Unrecognized image container.") }
        if kind == "jpeg" || kind == "webp" { notes.append(Container.lossyNotes) }

        var search = Search(control: control)

        for item in Container.containerCandidates(data) {
            var s = Score.scoreText(item.text, framed: true)
            if s <= 0 {
                if item.text.pyLen >= 2 && Score.printableRatio(item.text) >= 0.92 {
                    s = min(1.0, 0.86 + Double(min(item.text.pyLen, 20)) / 200.0)
                } else {
                    continue
                }
            }
            search.append(
                DecodeCandidate(layout: item.layout, text: item.text, score: s, framed: true, family: "container"))
        }

        let (pixels, _, loadNotes) = Container.loadRawRGB(data)
        notes.append(contentsOf: loadNotes)
        var hotspots: [Hotspot] = []

        if let rgb = pixels {
            let dense = Container.lsbSafeKind(kind)
            if dense {
                control.progress("decode-lsb", nil)
                search.collectLSB(rgb, box: nil, layouts: Layouts.all[...])
                if !search.strong {
                    control.progress("decode-scanlines", nil)
                    for hit in Scanlines.hits(rgb, control: control) {
                        search.append(
                            DecodeCandidate(
                                layout: hit.layout, text: hit.text, score: hit.score, framed: true,
                                family: "lsb", bbox: hit.box))
                        if search.strong { break }
                    }
                }
            } else {
                notes.append("Decoded pixels used for localized LSB hunt. JPEG/WebP may have damaged exact bits.")
            }

            control.progress("decode-hotspots", nil)
            hotspots = Hotspots.find(rgb)
            var seenBoxes = Set<DecodeBox>()
            var qrDone = Set<DecodeBox>()
            for (n, hs) in hotspots.enumerated() {
                if search.strong || control.isCancelled() { break }
                control.progress("decode-hotspots", Double(n) / Double(hotspots.count))
                if dense {
                    var tried = 0
                    Hotspots.forEachPatchWindow(imageWidth: rgb.width, imageHeight: rgb.height, hotspot: hs) { win in
                        let box = DecodeBox(x: win.x, y: win.y, w: win.w, h: win.h)
                        if !seenBoxes.insert(box).inserted { return true }
                        if win.w * win.h == 0 || min(win.w, win.h) < 8 { return true }
                        tried += 1
                        if tried & 255 == 0 && control.isCancelled() { return false }
                        search.collectLSB(rgb, box: box, layouts: Layouts.all[0..<6])
                        return !search.strong
                    }
                }
                let pad = hs.pad(imageWidth: rgb.width, imageHeight: rgb.height, margin: 16)
                let padBox = DecodeBox(x: pad.x, y: pad.y, w: pad.w, h: pad.h)
                if !qrDone.contains(padBox) && !search.strong {
                    qrDone.insert(padBox)
                    for text in BitplaneQR.decode(pad.crop(rgb)) {
                        let s = max(Score.scoreText(text, framed: true), 0.92)
                        search.append(
                            DecodeCandidate(
                                layout: "qr-bitplane", text: text, score: s, framed: true, family: "qr",
                                bbox: padBox))
                    }
                }
            }

            if kind == "jpeg" && !control.isCancelled() {
                control.progress("decode-jsteg", nil)
                var boxes: [DecodeBox?] = [nil]
                for h in hotspots.prefix(4) { boxes.append(DecodeBox(x: h.x, y: h.y, w: h.w, h: h.h)) }
                search.collectJSteg(data, boxes: boxes)
            }
        }

        let phrase = passphrase.flatMap { $0.isEmpty ? nil : $0 }
        if let hit = HideMessage.read(data: data, passphrase: phrase) {
            absorb(hit, search: &search, notes: &notes)
        }
        if let rgb = pixels, let hit = HideMessage.read(raster: rgb, passphrase: phrase) {
            absorb(hit, search: &search, notes: &notes)
        }

        let accept = Layouts.acceptScore
        var hidden: [Int] = []
        var containers: [Int] = []
        var others: [Int] = []
        for (i, c) in search.scored.enumerated() where c.score >= accept {
            if c.layout.hasPrefix("hide-") {
                hidden.append(i)
            } else if c.family == "container" {
                containers.append(i)
            } else {
                others.append(i)
            }
        }
        // Best score, then longest text, then layout id by code point; ties keep discovery order.
        let scored = search.scored
        let lengths = scored.map { $0.text.unicodeScalars.count }
        func ranked(_ a: Int, _ b: Int) -> Bool {
            if scored[a].score != scored[b].score { return scored[a].score > scored[b].score }
            if lengths[a] != lengths[b] { return lengths[a] > lengths[b] }
            let la = scored[a].layout.unicodeScalars
            let lb = scored[b].layout.unicodeScalars
            if la.lexicographicallyPrecedes(lb) { return true }
            if lb.lexicographicallyPrecedes(la) { return false }
            return a < b
        }
        others.sort(by: ranked)
        containers.sort(by: ranked)
        hidden.sort(by: ranked)
        let ordered = (hidden + containers + others).prefix(5).map { scored[$0] }
        let top = ordered.first

        if let first = hotspots.first {
            notes.append(
                "LSB hotspot at (\(first.x),\(first.y)) \(first.w)x\(first.h) "
                    + "corr=\(PyFormat.fixed(first.corr, 3)) (blind tile hunt, no prior box).")
        }
        guard let top else {
            notes.append(
                "No keyless plaintext. Encrypted stego, vendor IDs (SynthID, Digimarc), "
                    + "and neural marks will not print here.")
            if (kind == "jpeg" || kind == "webp") && !hotspots.isEmpty {
                notes.append(
                    "A localized LSB anomaly was found. If the original was a PNG, "
                        + "the payload may still be intact there. This JPEG/WebP likely damaged the bits.")
            }
            return DecodeResult(
                found: false, family: "none", text: nil, layout: nil, confidence: 0.0, candidates: [],
                notes: unique(notes), kind: kind, hotspots: hotspots)
        }
        let known: Set<String> = ["container", "lsb", "qr", "jsteg"]
        return DecodeResult(
            found: true, family: known.contains(top.family) ? top.family : "lsb", text: top.text,
            layout: top.layout, confidence: top.score, candidates: ordered, notes: unique(notes), kind: kind,
            hotspots: hotspots)
    }

    private static func absorb(_ hit: HideHit, search: inout Search, notes: inout [String]) {
        if let text = hit.text, !text.isEmpty {
            search.append(
                DecodeCandidate(
                    layout: hit.layout, text: text, score: 0.99, framed: true,
                    family: hit.method == "lsb" ? "lsb" : "container", bbox: hit.box))
        } else if hit.sealed {
            notes.append(hit.rejected ? HideMessage.rejectedNote : HideMessage.sealedNote)
        }
    }

    private static func unique(_ rows: [String]) -> [String] {
        var seen = Set<String>()
        return rows.filter { seen.insert($0).inserted }
    }

    /// Candidates collected so far and the scratch buffers the LSB walks reuse.
    private struct Search {
        var control: RunControl
        var scored: [DecodeCandidate] = []
        /// True once an LSB, QR, or JSteg candidate of 8 or more characters scores 0.90 or higher.
        var strong = false
        private var packed: [UInt8] = []
        private var reversed: [UInt8] = []
        private var candidates: [Score.RunCandidate] = []

        init(control: RunControl) {
            self.control = control
        }

        mutating func append(_ c: DecodeCandidate) {
            if !strong && c.score >= 0.90 && (c.family == "lsb" || c.family == "qr" || c.family == "jsteg")
                && c.text.unicodeScalars.count >= 8
            {
                strong = true
            }
            scored.append(c)
        }

        /// Try every layout on the whole image or on one rectangle of it. Layouts that
        /// differ only in bit order share one walk: LSB-first bytes are the MSB-first
        /// bytes with each byte bit-reversed.
        mutating func collectLSB(_ image: Raster, box: DecodeBox?, layouts: ArraySlice<LSBLayout>) {
            var walked: (walk: String, bit: Int)? = nil
            for layout in layouts {
                guard let walk = LSB.Walk(layout.walk) else { continue }
                if walked == nil || walked!.walk != layout.walk || walked!.bit != layout.bit {
                    LSB.packRegion(
                        image, x0: box?.x ?? 0, y0: box?.y ?? 0, width: box?.w ?? image.width,
                        height: box?.h ?? image.height, walk: walk, bit: layout.bit, into: &packed)
                    walked = (layout.walk, layout.bit)
                }
                if layout.msbFirst {
                    collect(from: packed, layout: layout.id, family: "lsb", box: box)
                } else {
                    reversed.removeAll(keepingCapacity: true)
                    let table = LSB.bitReverse
                    table.withUnsafeBufferPointer { t in
                        for b in packed { reversed.append(t[Int(b)]) }
                    }
                    collect(from: reversed, layout: layout.id, family: "lsb", box: box)
                }
            }
        }

        /// JSteg walks of the luma plane: the whole image, then the first four hotspots.
        mutating func collectJSteg(_ data: [UInt8], boxes: [DecodeBox?]) {
            guard let dct = try? JPEGCodec.readDCT(data), let luma = dct.components.first else { return }
            for box in boxes {
                let walks = JSteg.payloads(
                    blocks: luma.blocks, blocksWide: luma.blocksWide, blocksHigh: luma.blocksHigh, box: box)
                for walk in walks {
                    collect(from: walk.raw, layout: walk.layout, family: "jsteg", box: box)
                }
            }
        }

        mutating func collect(from raw: [UInt8], layout: String, family: String, box: DecodeBox?) {
            // A payload under the framed minimum is too short to score above zero.
            Score.runCandidates(raw, minLength: Layouts.minFramedChars, into: &candidates)
            for cand in candidates {
                let text: String? = raw.withUnsafeBufferPointer {
                    Score.utf8Text(UnsafeBufferPointer(rebasing: $0[cand.range]))
                }
                guard let text else { continue }
                let s = Score.scoreText(text, framed: cand.framed)
                if s < Layouts.acceptScore { continue }
                append(
                    DecodeCandidate(layout: layout, text: text, score: s, framed: cand.framed, family: family, bbox: box))
            }
        }
    }
}
