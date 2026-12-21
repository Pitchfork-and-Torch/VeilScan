/// Palette-index LSB before the palette expands to RGB. Port of `veilscan.hunt.palette`.
public enum Palette {
    /// The index plane of a paletted image, or nil for any other mode.
    public static func indexArray(_ image: DecodedImage) -> Raster? {
        guard image.mode == "P" else { return nil }
        return Raster(width: image.width, height: image.height, channels: 1, pixels: image.pixels)
    }

    /// Every packed stream the sweep inspects, in sweep order. `body` returns false to stop.
    public static func forEachStream(
        _ index: Raster?, deep: Bool = false, _ body: (_ layout: String, _ raw: [UInt8]) -> Bool
    ) {
        guard let index, index.channels == 1, index.pixels.count >= 16 else { return }
        let orders = ["row", "col", "snake"]
        var prefix: [String: [UInt8]] = [:]
        for order in orders {
            prefix[order] = Zsteg.orderedPrefix(index, channels: [0], order: order, nPixels: HuntPayloads.sampleBytes * 8)
        }
        for bit in 0..<(deep ? 8 : 4) {
            for order in orders {
                for msbFirst in [true, false] {
                    let raw = Zsteg.packPlane(prefix[order]!, bit: bit, msbFirst: msbFirst)
                    if raw.isEmpty { continue }
                    let layout = "palette-b\(bit)-\(msbFirst ? "msb" : "lsb")-\(order)"
                    if !body(layout, raw) { return }
                }
            }
        }
    }

    /// Findings of the sweep, in sweep order. `emit` returns false to stop early.
    public static func forEachFinding(
        _ index: Raster?, pattern: FlagPattern, deep: Bool = false, stopOnFlag: Bool = false,
        _ emit: (HuntFinding) -> Bool
    ) {
        var seen = Set<String>()
        var nOut = 0
        forEachStream(index, deep: deep) { layout, raw in
            var go = true
            HuntPayloads.inspectPayload(raw, pattern) { hit in
                let key = hit.text.pyPrefix(200) + layout
                if !seen.insert(key).inserted { return true }
                nOut += 1
                var extra = JSONObject()
                extra["flags"] = JSONValue(hit.flags)
                extra["kind"] = .string(hit.kind)
                let finding = HuntFinding(
                    family: "palette", method: layout, confidence: hit.confidence, evidence: hit.kind,
                    text: hit.text.isEmpty ? nil : hit.text, flagHit: !hit.flags.isEmpty, extra: extra)
                if !emit(finding) || (stopOnFlag && !hit.flags.isEmpty) || nOut >= 24 {
                    go = false
                }
                return go
            }
            return go
        }
    }

    /// `iter_palette_findings` collected into a list.
    public static func findings(
        _ index: Raster?, pattern: FlagPattern, deep: Bool = false, stopOnFlag: Bool = false
    ) -> [HuntFinding] {
        var out: [HuntFinding] = []
        forEachFinding(index, pattern: pattern, deep: deep, stopOnFlag: stopOnFlag) {
            out.append($0)
            return true
        }
        return out
    }
}
