// Sample LSB walks. Port of `_lsb_findings` in `veilscan.hunt.audio`.

enum AudioLSB {
    /// `pack_bits` over one walk of one bit plane, limited to the bytes that get inspected.
    ///
    /// `channel` nil walks the interleaved samples. The reference packs the whole walk and
    /// then reads only the first `AudioPayload.sampleBytes` bytes of it.
    static func packedWalk(
        _ pcm: WavPCM, channel: Int?, bit: Int, reverse: Bool, msbFirst: Bool
    ) -> [UInt8] {
        let step = channel == nil ? 1 : pcm.channels
        let first = channel ?? 0
        let count = channel == nil ? pcm.samples.count : pcm.frames
        let bytes = min(count / 8, AudioPayload.sampleBytes)
        if bytes == 0 { return [] }
        var out = [UInt8](repeating: 0, count: bytes)
        let shift = UInt16(bit)
        pcm.samples.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                var index = reverse ? first + (count - 1) * step : first
                let delta = reverse ? -step : step
                for b in 0..<bytes {
                    var acc: UInt8 = 0
                    if msbFirst {
                        for _ in 0..<8 {
                            let v = UInt8((UInt16(bitPattern: src[index]) >> shift) & 1)
                            acc = (acc << 1) | v
                            index += delta
                        }
                    } else {
                        for k in 0..<8 {
                            let v = UInt8((UInt16(bitPattern: src[index]) >> shift) & 1)
                            acc |= v << UInt8(k)
                            index += delta
                        }
                    }
                    dst[b] = acc
                }
            }
        }
        return out
    }

    static func findings(_ pcm: WavPCM, flags cre: FlagPattern, deep: Bool, stopOnFlag: Bool) -> [HuntFinding] {
        var walks: [(name: String, channel: Int?)] = []
        for i in 0..<pcm.channels { walks.append(("ch\(i)", i)) }
        if pcm.channels > 1 { walks.append(("interleaved", nil)) }
        var seen = Set<String>()
        var out: [HuntFinding] = []
        let width = pcm.bits == 8 ? "pcm8" : "pcm16"
        for walk in walks {
            let size = walk.channel == nil ? pcm.samples.count : pcm.frames
            if size < 16 { continue }
            for bit in 0..<(deep ? 3 : 1) {
                for reverse in [false, true] {
                    for msbFirst in [true, false] {
                        let raw = packedWalk(pcm, channel: walk.channel, bit: bit, reverse: reverse, msbFirst: msbFirst)
                        if raw.isEmpty { continue }
                        let method =
                            "\(width)-\(walk.name)-b\(bit)-\(reverse ? "rev" : "fwd")-\(msbFirst ? "msb" : "lsb")"
                        var done = false
                        AudioPayload.inspect(raw, flags: cre) { hit in
                            let key = hit.text.pyPrefix(180) + method
                            if !seen.insert(key).inserted { return true }
                            var extra = JSONObject()
                            extra["flags"] = JSONValue(hit.flags)
                            extra["kind"] = .string(hit.kind)
                            out.append(
                                HuntFinding(
                                    family: "audio", method: method, confidence: hit.confidence,
                                    evidence: "pcm sample LSB", text: hit.text.isEmpty ? nil : hit.text,
                                    flagHit: true, extra: extra))
                            if stopOnFlag || out.count >= 8 {
                                done = true
                                return false
                            }
                            return true
                        }
                        if done { return out }
                    }
                }
            }
        }
        return out
    }
}
