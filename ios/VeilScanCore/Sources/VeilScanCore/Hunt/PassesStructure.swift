/// Structure passes: EXIF text, PNG structure, JPEG frame height, and later frames.
/// Port of `veilscan.hunt.passes.structure`.
///
/// Nothing is written to disk, so a finding that would name a saved file carries no artifact.
public enum StructurePasses {
    static let maxArtifactPixels = 64_000_000

    public static let all: [HuntPass] = [
        HuntPass(name: "exif-text", kinds: ["jpeg", "png", "webp", "tiff"], order: 12, run: exifText),
        HuntPass(name: "png-structure", kinds: ["png"], order: 14, run: pngStructure),
        HuntPass(name: "bmp-height", kinds: ["bmp"], order: 16, run: bmpHeight),
        HuntPass(name: "jpeg-height", kinds: ["jpeg"], order: 16, run: jpegHeight),
        HuntPass(name: "frames", kinds: ["gif", "png", "webp", "tiff"], order: 78, run: frames),
    ]

    /// Text of a payload when at least nine in ten characters are printable.
    static func textOf(_ raw: [UInt8]) -> String? {
        if raw.isEmpty { return nil }
        let text = raw.utf8String() ?? raw.latin1String()
        var total = 0
        var printable = 0
        for u in text.unicodeScalars {
            total += 1
            if PyChar.isPrintable(u) || u == "\t" || u == "\n" || u == "\r" { printable += 1 }
        }
        if Double(printable) < Double(total) * 0.9 { return nil }
        return text.pyPrefix(4096)
    }

    /// Rows `from...` of a raster.
    static func rows(_ raster: Raster, from: Int) -> Raster {
        let start = min(max(from, 0), raster.height)
        let stride = raster.width * raster.channels
        return Raster(
            width: raster.width, height: raster.height - start, channels: raster.channels,
            pixels: Array(raster.pixels[(start * stride)...]))
    }

    /// RGB with an opaque alpha channel added.
    static func opaque(_ rgb: Raster) -> Raster {
        let n = rgb.width * rgb.height
        var out = [UInt8](repeating: 255, count: n * 4)
        rgb.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for i in 0..<n {
                    dst[i * 4] = src[i * 3]
                    dst[i * 4 + 1] = src[i * 3 + 1]
                    dst[i * 4 + 2] = src[i * 3 + 2]
                }
            }
        }
        return Raster(width: rgb.width, height: rgb.height, channels: 4, pixels: out)
    }

    // MARK: - EXIF

    static func exifText(_ ctx: HuntContext) {
        let data = ctx.data
        var have = Set<String>()
        for f in ctx.result.findings where f.depth == ctx.depth && f.method.hasPrefix("exif:") {
            have.insert((f.text ?? "").pyStrip())
        }
        for block in ExifText.exifBlocks(data, kind: ctx.kind) {
            let tiff = data.slice(block.start, block.end)
            let read = ExifText.readExif(tiff)
            for item in read.texts {
                if !have.insert(item.text).inserted { continue }
                let hits = ctx.cre.findFlags(item.text)
                var extra: JSONObject = ["key": .string(item.name), "ifd": .string(item.ifd)]
                if HuntTiers.exifTagIsStandard(item.name, item.text) {
                    extra["standard"] = .bool(true)
                }
                ctx.emit(
                    HuntFinding(
                        family: "container", method: "exif:\(item.name)", confidence: hits.isEmpty ? 0.80 : 0.95,
                        evidence: "EXIF \(item.ifd) \(item.name)", text: item.text,
                        offset: block.start + item.offset, length: item.text.pyLen, flagHit: !hits.isEmpty,
                        extra: extra),
                    flags: hits)
                if ctx.done() { return }
            }
            if let (off, length) = read.thumbnail, ctx.kind != "tiff" {
                let thumb = tiff.slice(off, off + length)
                // The thumbnail is part of the metadata block, not a carved file.
                ctx.ignoreSpans.append((block.spanStart, block.end))
                let hits = ctx.cre.findFlags(bytes: thumb)
                let fid = ctx.emit(
                    HuntFinding(
                        family: "container", method: "exif-thumbnail", confidence: 0.80,
                        evidence: "EXIF thumbnail, \(length) bytes", offset: block.start + off, length: length,
                        flagHit: !hits.isEmpty, extra: ["standard": .bool(true)]),
                    flags: hits)
                if hits.isEmpty {
                    ctx.child(thumb, label: "exif-thumbnail", parent: fid, lossless: false)
                }
                if ctx.done() { return }
            }
        }
    }

    // MARK: - PNG

    static func pngStructure(_ ctx: HuntContext) {
        let budget = ctx.budget
        let size = HuntImage.declaredSize(ctx.data)
        var countRows = false
        if let size {
            let area = HuntImage.area(size.width, size.height)
            countRows = area > 0 && area <= budget.maxPixels
        }
        guard let st = PNGStructure.readStructure(ctx.data, countRows: countRows) else { return }

        for chunk in st.badCRC.prefix(8) {
            let name = chunk.name
            var evidence = "\(name) chunk at offset \(chunk.offset): stored CRC does not match the chunk bytes"
            if chunk.type == [0x49, 0x48, 0x44, 0x52], let recovered = st.recovered {
                evidence += "; size \(recovered.width)x\(recovered.height) reproduces the stored CRC"
            }
            ctx.emit(
                HuntFinding(
                    family: "structure", method: "png-crc", confidence: 0.90, evidence: evidence,
                    offset: chunk.offset, length: chunk.length + 12, extra: ["chunk": .string(name)]))
        }
        if st.badCRC.count > 8 {
            ctx.note("\(st.badCRC.count) PNG chunks have a CRC mismatch; the first 8 are listed.")
        }

        if st.rawCapped {
            budget.skip(
                "PNG image data past the declared rows", "counted \(st.rawBytes) bytes, the stream holds more")
        }

        var trueSize: (width: Int, height: Int)?
        var method = ""
        var evidence = ""
        if let recovered = st.recovered, recovered != (st.width, st.height) {
            trueSize = recovered
            method = "png-size-recovered"
            evidence =
                "header declares \(st.width)x\(st.height); the pixel data and the stored IHDR CRC "
                + "fit \(recovered.width)x\(recovered.height)"
        } else if st.hiddenRows > 0 {
            // A small file must not buy a large hunt. Hidden rows are rebuilt up to the
            // largest of one stream's inflate cap, four declared pictures, and 32 times
            // the file, which a cut photo or screenshot never reaches.
            let (four, over) = st.expected.multipliedReportingOverflow(by: 4)
            let roomBytes = max(budget.maxInflateBytes, over ? Int.max : four, 32 * ctx.data.count)
            let room = max(1, roomBytes / st.stride)
            if st.hiddenRows > room {
                budget.skip(
                    "PNG rows past the declared height",
                    "\(st.hiddenRows - room) of \(st.hiddenRows) hidden rows not hunted, "
                        + "rebuild limit \(roomBytes) bytes (max_inflate_bytes, the declared size, or the file size)")
            }
            trueSize = (st.width, st.height + min(st.hiddenRows, room))
            method = "png-hidden-rows"
            evidence =
                "pixel data holds \(st.rowsPresent) rows, header declares \(st.height): "
                + "\(st.hiddenRows) rows are not shown"
        }
        if let trueSize {
            if HuntImage.area(trueSize.width, trueSize.height) <= min(budget.maxPixels, maxArtifactPixels) {
                let rebuilt = HuntImage.pngPixelCopy(
                    ctx.data,
                    ihdr: PNGStructure.ihdrBody(
                        width: trueSize.width, height: trueSize.height, depth: st.depth, color: st.color,
                        interlace: st.interlace))
                if let arrays = HuntImage.decodePNGArrays(rebuilt) {
                    var extra: JSONObject = [
                        "declared": [.int(st.width), .int(st.height)],
                        "recovered": [.int(trueSize.width), .int(trueSize.height)],
                    ]
                    if method == "png-hidden-rows" && trueSize.height < st.rowsPresent {
                        extra = [
                            "declared": [.int(st.width), .int(st.height)],
                            "recovered": [.int(st.width), .int(st.rowsPresent)],
                            "rebuilt": [.int(trueSize.width), .int(trueSize.height)],
                        ]
                    }
                    let fid = ctx.emit(
                        HuntFinding(
                            family: "structure", method: method, confidence: 0.92, evidence: evidence, extra: extra))
                    var index = arrays.index
                    var rgba = arrays.rgba
                    let label: String
                    if trueSize.width == st.width && trueSize.height > st.height {
                        // Only the rows the header hides. The shown rows are hunted as the file.
                        index = index.map { rows($0, from: st.height) }
                        rgba = rows(rgba, from: st.height)
                        label = "png-hidden-rows"
                    } else {
                        label = "png-full-size"
                    }
                    ctx.childPixels(index: index, rgba: rgba, label: label, parent: fid)
                    if ctx.done() { return }
                }
            } else {
                budget.skip("PNG full-size rebuild", "\(trueSize.width)x\(trueSize.height) is over max_pixels")
            }
        }

        let surplus = st.surplus
        if !surplus.isEmpty && st.hiddenRows == 0 && st.recovered == nil {
            let hits = ctx.cre.findFlags(bytes: surplus)
            let fid = ctx.emit(
                HuntFinding(
                    family: "structure", method: "png-idat-surplus", confidence: hits.isEmpty ? 0.85 : 0.95,
                    evidence: "\(surplus.count) bytes in the image stream after the last declared row",
                    text: textOf(surplus), length: surplus.count, flagHit: !hits.isEmpty),
                flags: hits, ladder: false)
            if hits.isEmpty && !ctx.child(surplus, label: "png-idat-surplus", parent: fid) {
                ctx.ladderBlob(surplus, parent: fid, origin: "structure/png-idat-surplus")
            }
            if ctx.done() { return }
        }

        if !st.afterZlib.isEmpty {
            let raw = st.afterZlib
            let inner = boundedInflate(raw, budget: budget, what: "PNG second zlib stream") ?? []
            var evidence = "\(raw.count) bytes in IDAT after the end of the image zlib stream"
            if !inner.isEmpty {
                evidence += "; a second zlib stream of \(inner.count) bytes"
            }
            let payload = inner.isEmpty ? raw : inner
            let hits = ctx.cre.findFlags(bytes: payload)
            let fid = ctx.emit(
                HuntFinding(
                    family: "structure", method: "png-after-zlib", confidence: hits.isEmpty ? 0.88 : 0.97,
                    evidence: evidence, text: textOf(payload), length: raw.count, flagHit: !hits.isEmpty),
                flags: hits, ladder: false)
            if hits.isEmpty && !ctx.child(payload, label: "png-after-zlib", parent: fid) {
                ctx.ladderBlob(payload, parent: fid, origin: "structure/png-after-zlib")
            }
        }
    }

    // MARK: - BMP

    static func bmpHeight(_ ctx: HuntContext) {
        guard let found = HuntImage.bmpHiddenRows(ctx.data, maxPixels: ctx.budget.maxPixels) else { return }
        ctx.note(
            "BMP pixel data continues for \(found.extra) rows past the declared height \(found.height). "
                + "This is a structural note, not a payload claim.")
        let fid = ctx.emit(
            HuntFinding(
                family: "structure", method: "bmp-hidden-rows", confidence: 0.80,
                evidence:
                    "pixel data holds \(found.height + found.extra) rows of \(found.width) pixels, "
                    + "header declares \(found.height)",
                extra: [
                    "declared": [.int(found.width), .int(found.height)],
                    "recovered": [.int(found.width), .int(found.height + found.extra)],
                ]))
        if let hidden = found.hidden {
            ctx.childPixels(index: nil, rgba: opaque(hidden), label: "bmp-hidden-rows", parent: fid)
        }
    }

    // MARK: - JPEG

    static func jpegHeight(_ ctx: HuntContext) {
        if HuntImage.pixelGate(ctx.data, budget: ctx.budget) != nil { return }
        guard let frame = HuntImage.jpegFrame(ctx.data),
            let found = HuntJPEG.hiddenRows(ctx.data, maxPixels: ctx.budget.maxPixels)
        else { return }
        let height = frame.height
        ctx.note(
            "JPEG scan data continues past the declared height \(height) "
                + "(about \(found.full) rows decode). This is a structural note, not a payload claim.")
        let fid = ctx.emit(
            HuntFinding(
                family: "structure", method: "jpeg-hidden-rows", confidence: 0.80,
                evidence: "scan data decodes to about \(found.full) rows, frame header declares \(height)",
                extra: [
                    "declared": [.int(frame.width), .int(height)],
                    "recovered": [.int(frame.width), .int(found.full)],
                ]))
        let below = rows(found.rgb, from: height)
        ctx.childPixels(index: nil, rgba: opaque(below), label: "jpeg-hidden-rows", parent: fid, lossless: false)
    }

    // MARK: - Frames

    static func frames(_ ctx: HuntContext) {
        if ctx.pixelsOnly || HuntFrames.frameCount(ctx.data, kind: ctx.kind) < 2 { return }
        if HuntImage.pixelGate(ctx.data, budget: ctx.budget) != nil { return }
        var state = HuntFrames.FrameRead()
        let lossless = HuntFrames.losslessFrames(ctx.data, kind: ctx.kind)
        var fid: String?
        let later = HuntFrames.iterFrames(
            ctx.data, kind: ctx.kind, maxFrames: ctx.budget.maxFrames, maxPixels: ctx.budget.maxPixels,
            state: &state)
        for frame in later {
            if fid == nil {
                fid = ctx.emit(
                    HuntFinding(
                        family: "structure", method: "frames", confidence: 0.80,
                        evidence:
                            "\(ctx.kind) with \(state.count) frames or pages; each distinct one gets the pixel passes",
                        extra: ["standard": .bool(true), "frames": .int(state.count)]))
            }
            ctx.childPixels(
                index: frame.index, rgba: frame.rgba, label: "frame:\(frame.number)", parent: fid,
                lossless: lossless)
            if ctx.done() { break }
        }
        if let skipped = state.skipped {
            ctx.budget.skip("later frames", skipped)
        }
    }
}
