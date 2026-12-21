// Port of the read side of `veilscan.hunt.compressed_audio`: ID3 and Vorbis comment text, and the
// PCM decode that feeds the sample walks.

enum CompressedAudio {
    // MARK: ID3

    /// `_syncsafe`.
    private static func syncsafe(_ data: [UInt8], _ at: Int) -> Int {
        var n = 0
        for i in at..<(at + 4) { n = (n << 7) | Int(data[i] & 0x7F) }
        return n
    }

    private static func upToNul(_ raw: ArraySlice<UInt8>) -> [UInt8] {
        if let cut = raw.firstIndex(of: 0) { return Array(raw[raw.startIndex..<cut]) }
        return Array(raw)
    }

    /// `text.split("\x00", 1)[0]`.
    private static func upToNul(_ text: String) -> String {
        guard text.utf8.contains(0) else { return text }
        var view = String.UnicodeScalarView()
        for u in text.unicodeScalars {
            if u.value == 0 { break }
            view.append(u)
        }
        return String(view)
    }

    /// `" ".join(part for part in text.split("\x00") if part)`.
    private static func joinedParts(_ text: String) -> String {
        guard text.utf8.contains(0) else { return text }
        var view = String.UnicodeScalarView()
        var pendingGap = false
        var any = false
        for u in text.unicodeScalars {
            if u.value == 0 {
                pendingGap = any
                continue
            }
            if pendingGap {
                view.append(" ")
                pendingGap = false
            }
            view.append(u)
            any = true
        }
        return String(view)
    }

    /// NUL separated byte strings, each decoded on its own, joined by one space.
    private static func joinedParts(_ raw: ArraySlice<UInt8>, latin1: Bool) -> String {
        var parts: [String] = []
        for part in raw.split(separator: 0, omittingEmptySubsequences: true) {
            let bytes = Array(part)
            parts.append(latin1 ? bytes.latin1String() : bytes.utf8Lossy())
        }
        return parts.joined(separator: " ")
    }

    /// `_decode_text_blob`: one encoded string after an encoding byte.
    static func textBlob(_ buf: ArraySlice<UInt8>) -> String {
        guard let enc = buf.first else { return "" }
        let raw = buf.dropFirst()
        switch enc {
        case 0: return upToNul(raw).latin1String()
        case 1: return upToNul(AudioText.utf16WithBOM(Array(raw)))
        case 2: return upToNul(AudioText.utf16(Array(raw), bigEndian: true))
        case 3: return upToNul(raw).utf8Lossy()
        default: return ""
        }
    }

    /// `_decode_paired`: the two encoded strings of a TXXX frame.
    static func paired(_ buf: ArraySlice<UInt8>) -> String {
        guard let enc = buf.first else { return "" }
        return encodedParts(buf.dropFirst(), enc)
    }

    /// `_decode_comm`: COMM and USLT, past the encoding byte and the language code.
    static func comment(_ buf: ArraySlice<UInt8>) -> String {
        guard buf.count >= 5, let enc = buf.first else { return "" }
        return encodedParts(buf.dropFirst(4), enc)
    }

    private static func encodedParts(_ raw: ArraySlice<UInt8>, _ enc: UInt8) -> String {
        if enc == 1 { return joinedParts(AudioText.utf16WithBOM(Array(raw))) }
        if enc == 2 { return joinedParts(AudioText.utf16(Array(raw), bigEndian: true)) }
        return joinedParts(raw, latin1: enc == 0)
    }

    /// `_id3_frame_id`: four bytes of A-Z or 0-9.
    private static func isFrameID(_ data: [UInt8], _ at: Int) -> Bool {
        for i in at..<(at + 4) {
            let b = data[i]
            if !((b >= 48 && b <= 57) || (b >= 65 && b <= 90)) { return false }
        }
        return true
    }

    /// `id3_texts`: ID3v2.3 and v2.4 text, TXXX, COMM, USLT frames, then an ID3v1 tail.
    static func id3Texts(_ data: [UInt8]) -> [String] {
        var out: [String] = []
        let n = data.count
        if n >= 10 && data[0] == 0x49 && data[1] == 0x44 && data[2] == 0x33 && (data[3] == 3 || data[3] == 4) {
            let ver = data[3]
            var pos = 10
            let end = min(n, 10 + syncsafe(data, 6))
            if data[5] & 0x40 != 0 && pos + 4 <= end {
                // v2.4 counts the whole extended header; v2.3 counts what follows its size field.
                let step = ver == 4 ? syncsafe(data, pos) : 4 + data.u32be(pos)
                if step < 6 || pos + step > end {
                    pos = end
                } else {
                    pos += step
                }
            }
            while pos + 10 <= end {
                if !isFrameID(data, pos) { break }
                let size = ver == 4 ? syncsafe(data, pos + 4) : data.u32be(pos + 4)
                let start = pos + 10
                let chunk = data[start..<min(end, start + size)]
                let id = (data[pos], data[pos + 1], data[pos + 2], data[pos + 3])
                pos = start + size
                if chunk.isEmpty { continue }
                let text: String
                if id == (0x43, 0x4F, 0x4D, 0x4D) || id == (0x55, 0x53, 0x4C, 0x54) {
                    text = comment(chunk)
                } else if id == (0x54, 0x58, 0x58, 0x58) {
                    text = paired(chunk)
                } else if id.0 == 0x54 {
                    text = textBlob(chunk)
                } else {
                    continue
                }
                if !text.isEmpty { out.append(text) }
            }
        }
        if n >= 128 && data[n - 128] == 0x54 && data[n - 127] == 0x41 && data[n - 126] == 0x47 {
            let tail = n - 128
            for (a, b) in [(3, 33), (33, 63), (63, 93), (97, 127)] {
                let text = upToNul(data[(tail + a)..<(tail + b)]).latin1String().pyStrip()
                if !text.isEmpty { out.append(text) }
            }
        }
        return out
    }

    // MARK: FLAC metadata

    /// `flac_comment_texts`: every entry of the Vorbis comment blocks, bounded.
    static func flacCommentTexts(_ data: [UInt8]) -> [String] {
        let n = data.count
        if !(n >= 4 && data[0] == 0x66 && data[1] == 0x4C && data[2] == 0x61 && data[3] == 0x43) { return [] }
        var pos = 4
        var out: [String] = []
        for _ in 0..<64 {
            if pos + 4 > n { break }
            let head = data[pos]
            let length = (Int(data[pos + 1]) << 16) | (Int(data[pos + 2]) << 8) | Int(data[pos + 3])
            let start = pos + 4
            let end = start + length
            if end > n { break }
            pos = end
            if head & 0x7F == 4 && length >= 8 {
                var cursor = start + 4 + data.u32le(start)
                if cursor + 4 <= end {
                    let count = data.u32le(cursor)
                    cursor += 4
                    for _ in 0..<min(count, 64) {
                        if cursor + 4 > end { break }
                        let size = data.u32le(cursor)
                        cursor += 4
                        let stop = min(end, cursor + size)
                        if cursor < stop { out.append(Array(data[cursor..<stop]).utf8Lossy()) }
                        cursor += size
                    }
                }
            }
            if head & 0x80 != 0 { break }
        }
        return out
    }

    /// `_meta_findings`: one finding that lists every flag seen across the texts.
    static func metaFindings(_ texts: [String], flags cre: FlagPattern, method: String, evidence: String)
        -> [HuntFinding]
    {
        var found: [String] = []
        var seen = Set<String>()
        for text in texts {
            for flag in cre.findFlags(text) where seen.insert(flag).inserted { found.append(flag) }
        }
        if found.isEmpty { return [] }
        return [
            HuntFinding(
                family: "audio", method: method, confidence: 0.99, evidence: evidence, text: found[0].pyPrefix(4096),
                flagHit: true, extra: AudioWav.flagsExtra(found))
        ]
    }

    // MARK: PCM

    /// `decode_compressed_pcm`. FLAC decodes natively; MP3 needs the platform decoder, and without
    /// one the note is the one the reference gives when its decoder is not installed.
    static func decodePCM(_ data: [UInt8], kind: String) -> (WavPCM?, String) {
        let failed = "PCM decode failed (DecodeError). Metadata was still read."
        let sound: PCMAudio
        if kind == "flac" {
            guard let decoded = FLACDecoder.decode(data, frameLimit: AudioWav.maxSamples) else { return (nil, failed) }
            sound = decoded
        } else if kind == "mp3" {
            guard let decode = Platform.hooks.decodeAudio else {
                return (nil, "miniaudio is not installed. PCM walks skipped.")
            }
            guard let decoded = decode(data, "mp3") else { return (nil, failed) }
            sound = decoded
        } else {
            return (nil, "")
        }
        let channels = sound.channels
        if channels < 1 || channels > 8 { return (nil, "Decoded PCM channel count is not usable.") }
        var samples = sound.samples
        let usable = (samples.count / channels) * channels
        if usable < channels { return (nil, "Decoded PCM was empty.") }
        let keep = min(usable, AudioWav.maxSamples * channels)
        if samples.count > keep { samples.removeLast(samples.count - keep) }
        let rate = sound.sampleRate > 0 ? sound.sampleRate : 8000
        return (WavPCM(samples: samples, sampleRate: rate, bits: 16, channels: channels), "")
    }
}
