import Foundation
import VeilScanCore

// Single-module drivers for the image side of hunt. Each prints one JSON document
// with the same fields as the matching reference driver.

private func rasterJSON(_ r: Raster?) -> JSONValue {
    guard let r else { return .null }
    var o = JSONObject()
    o["shape"] = r.channels == 1 ? [.int(r.height), .int(r.width)] : [.int(r.height), .int(r.width), .int(r.channels)]
    o["sha256"] = .string(SHA256.hex(r.pixels))
    return .object(o)
}

private func sizeJSON(_ size: (width: Int, height: Int)?) -> JSONValue {
    guard let size else { return .null }
    return [.int(size.width), .int(size.height)]
}

private func findingsJSON(_ findings: [HuntFinding]) -> JSONValue {
    .array(findings.map { $0.toJSON() })
}

private func streamsJSON(_ run: ((String, [UInt8]) -> Bool) -> Void) -> JSONValue {
    var rows: [JSONValue] = []
    run { layout, raw in
        var o = JSONObject()
        o["layout"] = .string(layout)
        o["bytes"] = .int(raw.count)
        o["sha256"] = .string(SHA256.hex(raw))
        rows.append(.object(o))
        return true
    }
    return .array(rows)
}

let huntImageCommands: [String: CLICommand] = [
    "dev-zsteg-streams": { args in
        let (options, positional) = parseOptions(args, flags: ["deep"])
        guard positional.count == 1 else { fail("usage: dev-zsteg-streams FILE [--deep]") }
        let (_, rgba, _) = HuntImage.loadHuntImage(readFile(positional[0]))
        printJSON(streamsJSON { Zsteg.forEachStream(rgba, deep: options["deep"] != nil, $0) }, indent: nil)
    },
    "dev-palette-streams": { args in
        let (options, positional) = parseOptions(args, flags: ["deep"])
        guard positional.count == 1 else { fail("usage: dev-palette-streams FILE [--deep]") }
        let (index, _, _) = HuntImage.loadHuntImage(readFile(positional[0]))
        printJSON(streamsJSON { Palette.forEachStream(index, deep: options["deep"] != nil, $0) }, indent: nil)
    },
    "dev-zsteg": { args in
        let (options, positional) = parseOptions(args, flags: ["deep", "stop-on-flag"])
        guard positional.count == 1 else { fail("usage: dev-zsteg FILE [--deep] [--stop-on-flag]") }
        let (_, rgba, _) = HuntImage.loadHuntImage(readFile(positional[0]))
        printJSON(
            findingsJSON(
                Zsteg.findings(
                    rgba, pattern: .default, deep: options["deep"] != nil, stopOnFlag: options["stop-on-flag"] != nil)))
    },
    "dev-palette": { args in
        let (options, positional) = parseOptions(args, flags: ["deep", "stop-on-flag"])
        guard positional.count == 1 else { fail("usage: dev-palette FILE [--deep] [--stop-on-flag]") }
        let (index, _, _) = HuntImage.loadHuntImage(readFile(positional[0]))
        printJSON(
            findingsJSON(
                Palette.findings(
                    index, pattern: .default, deep: options["deep"] != nil, stopOnFlag: options["stop-on-flag"] != nil)))
    },
    "dev-png-structure": { args in
        let (options, positional) = parseOptions(args, flags: ["no-rows"])
        guard positional.count == 1 else { fail("usage: dev-png-structure FILE [--no-rows]") }
        guard let st = PNGStructure.readStructure(readFile(positional[0]), countRows: options["no-rows"] == nil) else {
            printJSON(.null)
            return
        }
        var o = JSONObject()
        o["chunks"] = .array(
            st.chunks.map { [.string($0.name), .int($0.offset), .int($0.length), .bool($0.crcOK)] })
        o["width"] = .int(st.width)
        o["height"] = .int(st.height)
        o["depth"] = .int(st.depth)
        o["color"] = .int(st.color)
        o["interlace"] = .int(st.interlace)
        o["stride"] = .int(st.stride)
        o["raw_bytes"] = .int(st.rawBytes)
        o["raw_capped"] = .bool(st.rawCapped)
        o["corrupt"] = .bool(st.corrupt)
        o["stream_ended"] = .bool(st.streamEnded)
        o["tail"] = [.int(st.tail.count), .string(SHA256.hex(st.tail))]
        o["after_zlib"] = [.int(st.afterZlib.count), .string(SHA256.hex(st.afterZlib))]
        o["bad_crc"] = .array(st.badCRC.map { .int($0.offset) })
        o["recovered"] = sizeJSON(st.recovered)
        o["rows_present"] = .int(st.rowsPresent)
        o["surplus"] = [.int(st.surplus.count), .string(SHA256.hex(st.surplus))]
        o["hidden_rows"] = .int(st.hiddenRows)
        printJSON(.object(o))
    },
    "dev-hunt-image": { args in
        let (options, positional) = parseOptions(args)
        guard positional.count == 1 else { fail("usage: dev-hunt-image FILE [--max-pixels N]") }
        let data = readFile(positional[0])
        let budget = HuntBudget.load(maxPixels: options["max-pixels"].flatMap { Int($0) })
        var o = JSONObject()
        o["declared_size"] = sizeJSON(HuntImage.declaredSize(data))
        if let frame = HuntImage.jpegFrame(data) {
            var f = JSONObject()
            f["width"] = .int(frame.width)
            f["height"] = .int(frame.height)
            f["progressive"] = .bool(frame.progressive)
            f["scan_offset"] = JSONValue(frame.scanOffset)
            f["sof_offset"] = .int(frame.sofOffset)
            o["jpeg_frame"] = .object(f)
        } else {
            o["jpeg_frame"] = .null
        }
        o["jpeg_data_short"] = sizeJSON(HuntImage.jpegDataShort(data))
        o["copy_sha256"] = .string(SHA256.hex(HuntImage.pngPixelCopy(data)))
        o["copy_frames_sha256"] = .string(SHA256.hex(HuntImage.pngPixelCopy(data, frames: true)))
        let (index, rgba, notes) = HuntImage.loadHuntImage(data, budget: budget)
        o["index"] = rasterJSON(index)
        o["rgba"] = rasterJSON(rgba)
        o["notes"] = JSONValue(notes)
        o["skipped"] = JSONValue(budget.notes())
        if let found = HuntImage.bmpHiddenRows(data, maxPixels: budget.maxPixels) {
            var b = JSONObject()
            b["width"] = .int(found.width)
            b["height"] = .int(found.height)
            b["extra"] = .int(found.extra)
            b["hidden"] = rasterJSON(found.hidden)
            b["full"] = rasterJSON(found.full)
            o["bmp"] = .object(b)
        } else {
            o["bmp"] = .null
        }
        printJSON(.object(o))
    },
    "dev-exif-text": { args in
        let (options, positional) = parseOptions(args, flags: ["raw"])
        guard positional.count == 1 else { fail("usage: dev-exif-text FILE [--raw]") }
        let data = readFile(positional[0])
        let blocks =
            options["raw"] != nil
            ? [ExifText.Block(start: 0, end: data.count, spanStart: 0)]
            : ExifText.exifBlocks(data, kind: Container.sniffKind(data))
        var rows: [JSONValue] = []
        for block in blocks {
            let read = ExifText.readExif(data.slice(block.start, block.end))
            var o = JSONObject()
            o["block"] = [.int(block.start), .int(block.end), .int(block.spanStart)]
            o["texts"] = .array(
                read.texts.map { [.string($0.name), .string($0.text), .string($0.ifd), .int($0.offset)] })
            o["thumbnail"] = read.thumbnail.map { [.int($0.offset), .int($0.length)] } ?? .null
            rows.append(.object(o))
        }
        printJSON(.array(rows), indent: nil)
    },
    "dev-bitplane-qr": { args in
        let (options, positional) = parseOptions(args, flags: ["deep"])
        guard positional.count == 1 else { fail("usage: dev-bitplane-qr FILE [--deep]") }
        let (index, rgba, _) = HuntImage.loadHuntImage(readFile(positional[0]))
        printJSON(
            findingsJSON(
                HuntBitplanes.qrFindings(
                    rgba: rgba, pattern: .default, deep: options["deep"] != nil, index: index)))
    },
    "dev-frames": { args in
        let (_, positional) = parseOptions(args, flags: [])
        guard positional.count == 1 else { fail("usage: dev-frames FILE") }
        let data = readFile(positional[0])
        let kind = Container.sniffKind(data)
        var state = HuntFrames.FrameRead()
        let frames = HuntFrames.iterFrames(
            data, kind: kind, maxFrames: 16, maxPixels: 64_000_000, state: &state)
        var o = JSONObject()
        o["count"] = .int(HuntFrames.frameCount(data, kind: kind))
        o["lossless"] = .bool(HuntFrames.losslessFrames(data, kind: kind))
        o["state_count"] = .int(state.count)
        o["skipped"] = JSONValue(state.skipped)
        o["frames"] = .array(
            frames.map { frame in
                var f = JSONObject()
                f["number"] = .int(frame.number)
                f["index"] = rasterJSON(frame.index)
                f["rgba"] = rasterJSON(frame.rgba)
                return .object(f)
            })
        printJSON(.object(o))
    },
    "dev-hidden-rows": { args in
        let (_, positional) = parseOptions(args, flags: [])
        guard positional.count == 1 else { fail("usage: dev-hidden-rows FILE") }
        let data = readFile(positional[0])
        var o = JSONObject()
        if let found = HuntJPEG.hiddenRows(data) {
            o["jpeg_full"] = .int(found.full)
            o["jpeg_rgb"] = rasterJSON(found.rgb)
        } else {
            o["jpeg_full"] = .null
            o["jpeg_rgb"] = .null
        }
        if let found = HuntImage.bmpHiddenRows(data, maxPixels: 64_000_000) {
            var b = JSONObject()
            b["width"] = .int(found.width)
            b["height"] = .int(found.height)
            b["extra"] = .int(found.extra)
            b["hidden"] = rasterJSON(found.hidden)
            b["full"] = rasterJSON(found.full)
            o["bmp"] = .object(b)
        } else {
            o["bmp"] = .null
        }
        printJSON(.object(o))
    },
]
