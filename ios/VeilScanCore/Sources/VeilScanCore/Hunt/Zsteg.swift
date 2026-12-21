/// zsteg-class LSB walks. Port of `veilscan.hunt.zsteg`.
public enum Zsteg {
    static let chans = ["r", "g", "b", "a", "rgb", "bgr", "rgba"]
    static let orders = ["row", "col", "snake", "diag"]
    /// Walks tried only along the main diagonal: one channel per pixel, cycling R, G, B.
    static let diagOnly = ["cyc"]

    /// Payload inspection reads only the first `sampleBytes` of a stream, so a walk
    /// never needs more than this many bits.
    static let needBits = HuntPayloads.sampleBytes * 8

    static func walkChannels(_ walk: String) -> [Int]? {
        switch walk {
        case "r": return [0]
        case "g": return [1]
        case "b": return [2]
        case "a": return [3]
        case "rgb": return [0, 1, 2]
        case "bgr": return [2, 1, 0]
        case "rgba": return [0, 1, 2, 3]
        default: return nil
        }
    }

    /// First `nPixels` of the raster in row, column, snake, or diagonal order, keeping
    /// only `channels` of each pixel, in that order. Values come back interleaved.
    ///
    /// Only the rows or columns that hold the prefix are touched, so the cost does
    /// not grow with the image.
    public static func orderedPrefix(_ raster: Raster, channels: [Int], order: String, nPixels: Int) -> [UInt8] {
        let h = raster.height
        let w = raster.width
        let c = raster.channels
        let n = max(0, min(nPixels, h * w))
        if n == 0 || h == 0 || w == 0 { return [] }
        let k = channels.count
        var out: [UInt8]
        if order == "diag" {
            let m = min(h, w, n)
            out = [UInt8](repeating: 0, count: m * k)
            raster.pixels.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    var d = 0
                    for i in 0..<m {
                        let base = (i * w + i) * c
                        for ch in channels {
                            dst[d] = src[base + ch]
                            d += 1
                        }
                    }
                }
            }
            return out
        }
        out = [UInt8](repeating: 0, count: n * k)
        raster.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                var d = 0
                var left = n
                if order == "col" {
                    let cols = min(w, (n + h - 1) / h)
                    for x in 0..<cols {
                        var base = x * c
                        let take = min(h, left)
                        for _ in 0..<take {
                            for ch in channels {
                                dst[d] = src[base + ch]
                                d += 1
                            }
                            base += w * c
                        }
                        left -= take
                        if left == 0 { break }
                    }
                } else {
                    let rows = min(h, (n + w - 1) / w)
                    let snake = order == "snake"
                    for y in 0..<rows {
                        let take = min(w, left)
                        if snake && y & 1 == 1 {
                            var base = (y * w + w - 1) * c
                            for _ in 0..<take {
                                for ch in channels {
                                    dst[d] = src[base + ch]
                                    d += 1
                                }
                                base -= c
                            }
                        } else {
                            var base = y * w * c
                            for _ in 0..<take {
                                for ch in channels {
                                    dst[d] = src[base + ch]
                                    d += 1
                                }
                                base += c
                            }
                        }
                        left -= take
                        if left == 0 { break }
                    }
                }
            }
        }
        return out
    }

    /// Pack 0/1 values into bytes. A ragged tail shorter than 8 bits is dropped.
    public static func packPrefix(_ bits: [UInt8], msbFirst: Bool) -> [UInt8] {
        packPlane(bits, bit: 0, msbFirst: msbFirst)
    }

    /// Bit `bit` of every value, packed into bytes. A ragged tail shorter than 8 values is dropped.
    static func packPlane(_ values: [UInt8], bit: Int, msbFirst: Bool) -> [UInt8] {
        let n = values.count / 8
        if n == 0 { return [] }
        var out = [UInt8](repeating: 0, count: n)
        let shift = UInt8(bit)
        values.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                var s = 0
                if msbFirst {
                    for i in 0..<n {
                        var b: UInt8 = 0
                        for _ in 0..<8 {
                            b = (b << 1) | ((src[s] >> shift) & 1)
                            s += 1
                        }
                        dst[i] = b
                    }
                } else {
                    for i in 0..<n {
                        var b: UInt8 = 0
                        for j in 0..<8 {
                            b |= ((src[s] >> shift) & 1) << UInt8(j)
                            s += 1
                        }
                        dst[i] = b
                    }
                }
            }
        }
        return out
    }

    /// Full bit stream of one walk, for callers that want every bit.
    public static func walkBits(_ rgba: Raster, walk: String, bit: Int, order: String) -> [UInt8]? {
        guard let chans = walkChannels(walk), chans.max()! < rgba.channels else { return nil }
        let values = orderedPrefix(rgba, channels: chans, order: order, nPixels: rgba.width * rgba.height)
        let shift = UInt8(bit)
        return values.map { ($0 >> shift) & 1 }
    }

    /// Every packed stream the sweep inspects, in sweep order. `body` returns false to stop.
    public static func forEachStream(
        _ rgba: Raster?, deep: Bool = false, _ body: (_ layout: String, _ raw: [UInt8]) -> Bool
    ) {
        guard let rgba, rgba.channels >= 3 else { return }
        let bits = deep ? 8 : 4
        let hasAlpha = rgba.channels >= 4
        var prefix: [String: [UInt8]] = [:]
        for walk in chans + diagOnly {
            if (walk == "a" || walk == "rgba") && !hasAlpha { continue }
            let channels = walkChannels(walk) ?? [0]
            let needPixels = (needBits + channels.count - 1) / channels.count
            let cyc = diagOnly.contains(walk)
            for bit in 0..<bits {
                for order in cyc ? ["diag"] : orders {
                    let key = walk + "/" + order
                    let values: [UInt8]
                    if let have = prefix[key] {
                        values = have
                    } else {
                        if cyc {
                            let m = min(rgba.height, rgba.width, needPixels)
                            var v = [UInt8](repeating: 0, count: m)
                            for i in 0..<m {
                                v[i] = rgba.pixels[(i * rgba.width + i) * rgba.channels + i % 3]
                            }
                            values = v
                        } else {
                            values = orderedPrefix(rgba, channels: channels, order: order, nPixels: needPixels)
                        }
                        prefix[key] = values
                    }
                    if values.count < 16 { continue }
                    for msbFirst in [true, false] {
                        let raw = packPlane(values, bit: bit, msbFirst: msbFirst)
                        if raw.isEmpty { continue }
                        let layout = "\(walk)-b\(bit)-\(msbFirst ? "msb" : "lsb")-\(order)"
                        if !body(layout, raw) { return }
                    }
                }
            }
        }
    }

    /// Findings of the sweep, in sweep order. `emit` returns false to stop early.
    public static func forEachFinding(
        _ rgba: Raster?, pattern: FlagPattern, deep: Bool = false, stopOnFlag: Bool = false,
        _ emit: (HuntFinding) -> Bool
    ) {
        var seenText = Set<String>()
        var nOut = 0
        forEachStream(rgba, deep: deep) { layout, raw in
            var go = true
            HuntPayloads.inspectPayload(raw, pattern) { hit in
                let dedupe = hit.text.pyPrefix(200) + layout
                if !seenText.insert(dedupe).inserted { return true }
                nOut += 1
                var extra = JSONObject()
                extra["flags"] = JSONValue(hit.flags)
                extra["kind"] = .string(hit.kind)
                extra["name"] = JSONValue(hit.name)
                let finding = HuntFinding(
                    family: "zsteg", method: layout, confidence: hit.confidence, evidence: hit.kind,
                    text: hit.text.isEmpty ? nil : hit.text, flagHit: !hit.flags.isEmpty, extra: extra)
                if !emit(finding) || (stopOnFlag && !hit.flags.isEmpty) || nOut >= 48 {
                    go = false
                }
                return go
            }
            return go
        }
    }

    /// `iter_zsteg_findings` collected into a list.
    public static func findings(
        _ rgba: Raster?, pattern: FlagPattern, deep: Bool = false, stopOnFlag: Bool = false
    ) -> [HuntFinding] {
        var out: [HuntFinding] = []
        forEachFinding(rgba, pattern: pattern, deep: deep, stopOnFlag: stopOnFlag) {
            out.append($0)
            return true
        }
        return out
    }
}
