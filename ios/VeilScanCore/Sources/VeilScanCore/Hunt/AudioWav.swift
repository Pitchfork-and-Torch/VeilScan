// Port of the RIFF WAVE side of `veilscan.hunt.audio`: PCM parsing and the text chunks.

/// PCM samples as the sample walks see them. Port of `WavPcm`.
struct WavPCM {
    /// Interleaved frames. 16-bit samples are signed; 8-bit samples hold 0...255.
    var samples: [Int16]
    var sampleRate: Int
    var bits: Int
    var channels: Int

    var frames: Int { channels > 0 ? samples.count / channels : 0 }

    /// `samples[:, 0]` as float64.
    func firstChannel() -> [Double] {
        let n = frames
        var out = [Double](repeating: 0, count: n)
        samples.withUnsafeBufferPointer { src in
            var i = 0
            var j = 0
            while i < n {
                out[i] = Double(src[j])
                i += 1
                j += channels
            }
        }
        return out
    }
}

enum AudioWav {
    static let maxSamples = 2_000_000
    static let ixmlMax = 1_000_000

    static let infoIDs: Set<String> = [
        "IARL", "IART", "ICMS", "ICMT", "ICOP", "ICRD", "ICRP", "IDIM", "IDPI", "IENG", "IGNR", "IKEY",
        "ILGT", "IMED", "INAM", "IPLT", "IPRD", "ISBJ", "ISFT", "ISHP", "ISRC", "ISRF", "ITCH",
    ]

    private static let riff: [UInt8] = [0x52, 0x49, 0x46, 0x46]
    private static let wave: [UInt8] = [0x57, 0x41, 0x56, 0x45]

    static func isRiffWave(_ data: [UInt8]) -> Bool {
        data.count >= 12 && data.hasBytes(riff, at: 0) && data.hasBytes(wave, at: 8)
    }

    /// `_iter_riff_chunks`: (id, payload start, payload end, chunk offset) for every whole chunk.
    static func chunks(_ data: [UInt8]) -> [(id: UInt32, start: Int, end: Int, offset: Int)] {
        var out: [(id: UInt32, start: Int, end: Int, offset: Int)] = []
        if !isRiffWave(data) { return out }
        var pos = 12
        let n = data.count
        while pos + 8 <= n {
            let ln = data.u32le(pos + 4)
            let start = pos + 8
            let end = start + ln
            if end > n { break }
            out.append((UInt32(truncatingIfNeeded: data.u32be(pos)), start, end, pos))
            pos = end + (ln & 1)
        }
        return out
    }

    @inline(__always)
    private static func tag(_ s: StaticString) -> UInt32 {
        s.withUTF8Buffer { b in
            (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
        }
    }

    /// `parse_wav`: PCM 8/16-bit, 1 or 2 channels. Nil when the RIFF is not that.
    static func parse(_ data: [UInt8]) -> WavPCM? {
        if !isRiffWave(data) { return nil }
        var fmt: (format: Int, channels: Int, rate: Int, bits: Int)?
        var pcm: (start: Int, end: Int)?
        let fmtTag = tag("fmt ")
        let dataTag = tag("data")
        for c in chunks(data) {
            if c.id == fmtTag && c.end - c.start >= 16 {
                fmt = (data.u16le(c.start), data.u16le(c.start + 2), data.u32le(c.start + 4), data.u16le(c.start + 14))
            } else if c.id == dataTag && pcm == nil {
                pcm = (c.start, c.end)
            }
        }
        guard let fmt, let pcm else { return nil }
        let ch = fmt.channels
        if fmt.format != 1 || (ch != 1 && ch != 2) || (fmt.bits != 8 && fmt.bits != 16) || fmt.rate <= 0 {
            return nil
        }
        let width = fmt.bits / 8
        var frames = (pcm.end - pcm.start) / (width * ch)
        if frames > maxSamples { frames = maxSamples }
        let count = frames * ch
        var samples = [Int16](repeating: 0, count: count)
        data.withUnsafeBufferPointer { src in
            var p = pcm.start
            if width == 2 {
                for i in 0..<count {
                    samples[i] = Int16(bitPattern: UInt16(src[p]) | (UInt16(src[p + 1]) << 8))
                    p += 2
                }
            } else {
                for i in 0..<count {
                    samples[i] = Int16(src[p])
                    p += 1
                }
            }
        }
        return WavPCM(samples: samples, sampleRate: fmt.rate, bits: fmt.bits, channels: ch)
    }

    /// `_info_fields`: (name, text, file offset) for each known LIST/INFO sub-chunk.
    static func infoFields(_ data: [UInt8], start: Int, end: Int) -> [(name: String, text: String, offset: Int)] {
        var out: [(name: String, text: String, offset: Int)] = []
        if end - start < 4 || !data.hasBytes([0x49, 0x4E, 0x46, 0x4F], at: start) { return out }
        var pos = start + 4
        while pos + 8 <= end {
            let ln = data.u32le(pos + 4)
            let s = pos + 8
            let e = s + ln
            if e > end { break }
            var printable = true
            for k in 0..<4 where data[pos + k] < 32 || data[pos + k] > 126 { printable = false }
            if !printable { break }
            let name = String(decoding: data[pos..<pos + 4], as: UTF8.self)
            if infoIDs.contains(name) {
                out.append((name, AudioText.infoText(Array(data[s..<e])), s))
            }
            pos = e + (ln & 1)
        }
        return out
    }

    /// `wav_text_findings`: LIST/INFO text, the Broadcast Wave description, and iXML notes.
    static func textFindings(_ data: [UInt8], flags cre: FlagPattern) -> [HuntFinding] {
        var out: [HuntFinding] = []
        let listTag = tag("LIST")
        let bextTag = tag("bext")
        let ixmlTag = tag("iXML")
        for c in chunks(data) {
            if out.count >= 32 { break }
            if c.id == listTag {
                for field in infoFields(data, start: c.start, end: c.end) {
                    let text = field.text
                    if text.pyLen < 4 { continue }
                    let found = cre.findFlags(text)
                    if found.isEmpty && !text.pyIsPrintable { continue }
                    out.append(
                        HuntFinding(
                            family: "audio", method: "info:\(field.name)", confidence: found.isEmpty ? 0.75 : 0.98,
                            evidence: "RIFF LIST/INFO \(field.name)", text: text.pyPrefix(4096), offset: field.offset,
                            flagHit: !found.isEmpty, extra: flagsExtra(found)))
                    if out.count >= 32 { break }
                }
            } else if c.id == bextTag && c.end - c.start >= 256 {
                var stop = c.start
                while stop < c.start + 256 && data[stop] != 0 { stop += 1 }
                let desc = Array(data[c.start..<stop]).latin1String().pyStrip()
                if desc.pyLen < 4 { continue }
                let found = cre.findFlags(desc)
                if found.isEmpty && !desc.pyIsPrintable { continue }
                out.append(
                    HuntFinding(
                        family: "audio", method: "bext:description", confidence: found.isEmpty ? 0.75 : 0.98,
                        evidence: "Broadcast Wave bext description", text: desc.pyPrefix(4096), offset: c.offset + 8,
                        flagHit: !found.isEmpty, extra: flagsExtra(found)))
            } else if c.id == ixmlTag && c.end > c.start {
                let raw = Array(data[c.start..<min(c.end, c.start + ixmlMax)])
                let (method, text) = AudioXML.visible(AudioText.ixmlText(raw))
                if text.pyLen < 4 { continue }
                let found = cre.findFlags(text)
                if found.isEmpty && !AudioText.readable(text) { continue }
                out.append(
                    HuntFinding(
                        family: "audio", method: method, confidence: found.isEmpty ? 0.75 : 0.98,
                        evidence: "RIFF iXML", text: text.pyPrefix(4096), offset: c.offset + 8,
                        flagHit: !found.isEmpty, extra: flagsExtra(found)))
            }
        }
        return out
    }

    static func flagsExtra(_ flags: [String]) -> JSONObject {
        var extra = JSONObject()
        extra["flags"] = JSONValue(flags)
        return extra
    }
}

/// Text decoding with Python's "replace" error rules.
enum AudioText {
    /// `bytes.decode("utf-16-le" or "utf-16-be", "replace")`.
    static func utf16(_ raw: [UInt8], from start: Int = 0, bigEndian: Bool) -> String {
        var view = String.UnicodeScalarView()
        let n = raw.count
        view.reserveCapacity((n - start) / 2)
        let replacement = Unicode.Scalar(0xFFFD)!
        var q = start
        raw.withUnsafeBufferPointer { b in
            @inline(__always) func unit(_ i: Int) -> UInt32 {
                bigEndian ? (UInt32(b[i]) << 8) | UInt32(b[i + 1]) : UInt32(b[i]) | (UInt32(b[i + 1]) << 8)
            }
            while q + 1 < n {
                let ch = unit(q)
                if ch < 0xD800 || ch > 0xDFFF {
                    view.append(Unicode.Scalar(ch)!)
                    q += 2
                    continue
                }
                if ch >= 0xDC00 {
                    view.append(replacement)
                    q += 2
                    continue
                }
                if q + 3 >= n {
                    // A high surrogate with no whole unit after it: the rest is one error.
                    view.append(replacement)
                    q = n
                    break
                }
                let lo = unit(q + 2)
                if lo < 0xDC00 || lo > 0xDFFF {
                    view.append(replacement)
                    q += 2
                    continue
                }
                view.append(Unicode.Scalar(0x10000 + ((ch - 0xD800) << 10) + (lo - 0xDC00))!)
                q += 4
            }
        }
        if q < n { view.append(replacement) }
        return String(view)
    }

    /// `bytes.decode("utf-16", "replace")`: a BOM picks the byte order, little endian otherwise.
    static func utf16WithBOM(_ raw: [UInt8]) -> String {
        if raw.count >= 2 {
            if raw[0] == 0xFF && raw[1] == 0xFE { return utf16(raw, from: 2, bigEndian: false) }
            if raw[0] == 0xFE && raw[1] == 0xFF { return utf16(raw, from: 2, bigEndian: true) }
        }
        return utf16(raw, bigEndian: false)
    }

    /// `text.replace("\x00", "").strip()`.
    static func dropNulsAndStrip(_ text: String) -> String {
        if !text.utf8.contains(0) { return text.pyStrip() }
        var view = String.UnicodeScalarView()
        for u in text.unicodeScalars where u.value != 0 { view.append(u) }
        return String(view).pyStrip()
    }

    /// `_decode_info_text`.
    static func infoText(_ raw: [UInt8]) -> String {
        let n = raw.count
        let text: String
        if n >= 2 && raw[0] == 0xFF && raw[1] == 0xFE {
            text = utf16(raw, from: 2, bigEndian: false)
        } else if n >= 2 && raw[0] == 0xFE && raw[1] == 0xFF {
            text = utf16(raw, from: 2, bigEndian: true)
        } else if n >= 8 && n % 2 == 0 && allZero(raw, from: 1) {
            text = utf16(raw, bigEndian: false)
        } else if n >= 8 && n % 2 == 0 && allZero(raw, from: 0) {
            text = utf16(raw, bigEndian: true)
        } else {
            text = raw.latin1String()
        }
        return dropNulsAndStrip(text)
    }

    private static func allZero(_ raw: [UInt8], from first: Int) -> Bool {
        var i = first
        while i < raw.count {
            if raw[i] != 0 { return false }
            i += 2
        }
        return true
    }

    /// `_decode_ixml`: UTF-8, or UTF-16 when a BOM is present. The INFO path is the fallback.
    static func ixmlText(_ input: [UInt8]) -> String {
        var raw = input
        if raw.count >= 2 && ((raw[0] == 0xFF && raw[1] == 0xFE) || (raw[0] == 0xFE && raw[1] == 0xFF)) {
            if raw.count % 2 == 1 { raw.removeLast() }
            return dropNulsAndStrip(utf16(raw, from: 2, bigEndian: raw[0] == 0xFE))
        }
        while let last = raw.last, last == 0 { raw.removeLast() }
        if raw.count >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF { raw.removeFirst(3) }
        guard let text = raw.utf8String() else { return infoText(raw) }
        return dropNulsAndStrip(text)
    }

    /// `_readable`: printable once newlines and tabs are set aside.
    static func readable(_ text: String) -> Bool {
        for u in text.unicodeScalars {
            if u.value == 0x0A || u.value == 0x0D || u.value == 0x09 { continue }
            if !PyChar.isPrintable(u) { return false }
        }
        return true
    }
}
