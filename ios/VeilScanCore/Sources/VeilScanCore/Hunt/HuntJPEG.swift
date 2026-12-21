import Foundation

/// JPEG hidden rows and JSteg coefficient walks.
/// Port of `veilscan.hunt.jpeg`.
public enum HuntJPEG {
    /// Rows past the declared height are looked for up to this many pixels in all.
    public static let probePixels = 64_000_000
    static let mcu = 16

    /// (full height, RGB of the full frame) when scan data runs past the declared height.
    ///
    /// The frame header height is raised in an in-memory copy and the copy is
    /// decoded at 1/8 scale. Rows the scan has no data for come back as flat
    /// fill. Rows with picture content below the declared height mean the
    /// header hides them. One MCU row of slack is allowed for decoder padding.
    public static func hiddenRows(_ data: [UInt8], maxPixels: Int = probePixels) -> (full: Int, rgb: Raster)? {
        guard let frame = HuntImage.jpegFrame(data), frame.scanOffset != nil, HuntImage.jpegDataShort(data) == nil
        else { return nil }
        let width = frame.width
        let height = frame.height
        if width < 16 || height < 1 { return nil }
        let tall = min(65500, maxPixels / width)
        if tall < height + 4 * mcu { return nil }
        let at = frame.sofOffset + 5
        if at + 2 > data.count { return nil }

        func patched(_ h: Int) -> [UInt8] {
            var out = data
            out[at] = UInt8((h >> 8) & 0xFF)
            out[at + 1] = UInt8(h & 0xFF)
            return out
        }

        let small: Raster
        do {
            small = try JPEGCodec.decodeScaledGray(patched(tall), denominator: 8)
        } catch {
            return nil
        }
        if small.height < 1 || small.width < 1 { return nil }
        let scale = Double(tall) / Double(small.height)
        let aligned = ((height + mcu - 1) / mcu) * mcu + mcu
        let first = Int(ceil(Double(aligned) / scale))
        if first >= small.height { return nil }
        let belowRows = small.height - first
        if belowRows < 2 { return nil }

        var busyLast = -1
        var busyCount = 0
        small.pixels.withUnsafeBufferPointer { p in
            for y in first..<small.height {
                var lo = 255
                var hi = 0
                let row = y * small.width
                for x in 0..<small.width {
                    let v = Int(p[row + x])
                    if v < lo { lo = v }
                    if v > hi { hi = v }
                }
                if hi - lo > 6 {
                    busyCount += 1
                    busyLast = y - first
                }
            }
        }
        let need = max(2, Int(ceil(2.0 * Double(mcu) / scale)))
        if busyCount < need { return nil }
        let spanned = Double(first + busyLast + 1) * scale / Double(mcu)
        let full = min(tall, Int(ceil(spanned)) * mcu)
        if full <= height + mcu { return nil }
        do {
            let image = try JPEGCodec.decodeImage(patched(full))
            return (full, image.rgb())
        } catch {
            return nil
        }
    }

    /// Findings of the four luma JSteg walks, in walk order.
    public static func jstegFindings(
        _ data: [UInt8], pattern: FlagPattern, stopOnFlag: Bool = false
    ) -> [HuntFinding] {
        guard let dct = try? JPEGCodec.readDCT(data), let y = dct.components.first else { return [] }
        var seen = Set<String>()
        var nOut = 0
        var out: [HuntFinding] = []
        let walks = JSteg.payloads(
            blocks: y.blocks, blocksWide: y.blocksWide, blocksHigh: y.blocksHigh,
            maxBits: HuntPayloads.sampleBytes * 8)
        for (layout, raw) in walks {
            if raw.isEmpty { continue }
            var stop = false
            HuntPayloads.inspectPayload(raw, pattern) { hit in
                let key = layout + hit.text.pyPrefix(160)
                if !seen.insert(key).inserted { return true }
                nOut += 1
                var extra = JSONObject()
                extra["flags"] = JSONValue(hit.flags)
                extra["kind"] = .string(hit.kind)
                out.append(
                    HuntFinding(
                        family: "jsteg", method: layout, confidence: hit.confidence, evidence: hit.kind,
                        text: hit.text.isEmpty ? nil : hit.text, flagHit: !hit.flags.isEmpty, extra: extra))
                if (stopOnFlag && !hit.flags.isEmpty) || nOut >= 16 {
                    stop = true
                    return false
                }
                return true
            }
            if stop { break }
        }
        return out
    }
}
