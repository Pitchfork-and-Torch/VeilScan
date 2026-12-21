// Port of `veilscan.decode.scanlines`: scan each raster row for RGB/R/G/B LSB headers.

/// Row-by-row LSB search. Finds short patch payloads that start anywhere in a row.
public enum Scanlines {
    public struct Hit: Equatable, Sendable {
        public var layout: String
        public var text: String
        public var score: Double
        public var box: DecodeBox
    }

    /// Token and text hits along rows, in plane, row, bit-offset order. Stops at the first
    /// strong framed hit.
    public static func hits(_ image: Raster, control: RunControl = .none) -> [Hit] {
        let w = image.width
        let h = image.height
        let ch = image.channels
        guard ch >= 3, w > 0, h > 0 else { return [] }
        var hits: [Hit] = []
        // (layout, channel or nil for interleaved RGB, MSB first)
        let planes: [(String, Int?, Bool)] = [
            ("rgb-bit0-msb", nil, true),
            ("rgb-bit0-lsb", nil, false),
            ("r-bit0-msb", 0, true),
            ("g-bit0-msb", 1, true),
            ("b-bit0-msb", 2, true),
        ]
        let reverse = LSB.bitReverse
        var candidates: [Score.RunCandidate] = []
        var raw: [UInt8] = []
        // The row packed from bit 0, padded so every offset can read one byte ahead.
        var packed = [UInt8](repeating: 0, count: (3 * w + 7) / 8 + 1)
        for (layout, channel, msb) in planes {
            let chans = channel == nil ? 3 : 1
            let bits = w * chans
            let packedCount = (bits + 7) / 8
            for y in 0..<h {
                if control.isCancelled() { return hits }
                image.pixels.withUnsafeBufferPointer { px in
                    var acc: UInt8 = 0
                    var filled = 0
                    var at = 0
                    var p = y * w * ch
                    @inline(__always) func push(_ v: UInt8) {
                        acc = (acc << 1) | (v & 1)
                        filled += 1
                        if filled == 8 {
                            packed[at] = acc
                            at += 1
                            acc = 0
                            filled = 0
                        }
                    }
                    if let channel {
                        p += channel
                        for _ in 0..<w {
                            push(px[p])
                            p += ch
                        }
                    } else {
                        for _ in 0..<w {
                            push(px[p])
                            push(px[p + 1])
                            push(px[p + 2])
                            p += ch
                        }
                    }
                    if filled > 0 {
                        packed[at] = acc << UInt8(8 - filled)
                        at += 1
                    }
                    packed[at] = 0
                }
                for off in 0..<8 {
                    let count = (bits - off) / 8
                    if count <= 0 { continue }
                    raw.removeAll(keepingCapacity: true)
                    if off == 0 {
                        raw.append(contentsOf: packed[0..<count])
                    } else {
                        let shift = UInt16(8 - off)
                        for j in 0..<count {
                            let pair = (UInt16(packed[j]) << 8) | UInt16(packed[j + 1])
                            raw.append(UInt8(truncatingIfNeeded: pair >> shift))
                        }
                    }
                    if !msb {
                        for j in 0..<count { raw[j] = reverse[Int(raw[j])] }
                    }
                    _ = packedCount
                    // A payload under the framed minimum cannot score above zero.
                    Score.runCandidates(raw, minLength: Layouts.minFramedChars, into: &candidates)
                    for cand in candidates {
                        let text: String? = raw.withUnsafeBufferPointer {
                            Score.utf8Text(UnsafeBufferPointer(rebasing: $0[cand.range]))
                        }
                        guard let text else { continue }
                        let s = Score.scoreText(text, framed: cand.framed)
                        if s <= 0 { continue }
                        // Locate the text in the row by its ASCII form, as the reference does.
                        var needle: [UInt8] = []
                        var length = 0
                        for u in text.unicodeScalars {
                            needle.append(u.value < 0x80 ? UInt8(u.value) : 0x3F)
                            length += 1
                        }
                        var idx = raw.find(needle)
                        if idx < 0 { idx = 0 }
                        let bit0 = off + idx * 8
                        let x = min(w - 1, max(0, bit0 / chans))
                        let nPix = max(8, ((needle.count + 1) * 8 + chans - 1) / chans)
                        hits.append(
                            Hit(
                                layout: layout, text: text, score: s,
                                box: DecodeBox(x: x, y: y, w: min(nPix, w - x), h: 8)))
                        if s >= 0.93 && cand.framed && length >= 8 { return hits }
                    }
                }
            }
        }
        return hits
    }
}
