/// What an audio extractor hands back to the hunt pipeline.
public struct AudioPassResult {
    public var findings: [HuntFinding] = []
    public var notes: [String] = []
    public var artifacts: [String] = []

    public init() {}
}

/// WAV, MP3, and FLAC extractors. Port of `veilscan.hunt.audio` and `veilscan.hunt.compressed_audio`.
public enum AudioHunt {
    /// `audio_pass`: RIFF WAVE text chunks, sample LSB walks, and spectrogram payloads.
    public static func run(
        _ data: [UInt8], flags: FlagPattern, deep: Bool = false, stopOnFlag: Bool = false
    ) -> AudioPassResult {
        var passed = AudioPassResult()
        if !AudioWav.isRiffWave(data) { return passed }
        passed.findings.append(contentsOf: AudioWav.textFindings(data, flags: flags))
        if stopOnFlag && passed.findings.contains(where: { $0.flagHit }) { return passed }
        guard let pcm = AudioWav.parse(data), !pcm.samples.isEmpty else {
            passed.notes.append("RIFF WAVE is not PCM 8/16 mono or stereo. Sample LSB and spectrogram skipped.")
            return passed
        }
        fillPCMFindings(&passed, pcm, flags: flags, deep: deep, stopOnFlag: stopOnFlag)
        return passed
    }

    /// `compressed_pass`: ID3 and Vorbis comment text, then the PCM passes when a decoder is present.
    /// `kind` is "mp3" or "flac".
    public static func runCompressed(
        _ data: [UInt8], kind: String, flags: FlagPattern, deep: Bool = false, stopOnFlag: Bool = false
    ) -> AudioPassResult {
        var passed = AudioPassResult()
        if kind == "mp3" {
            let texts = CompressedAudio.id3Texts(data)
            passed.findings.append(
                contentsOf: CompressedAudio.metaFindings(texts, flags: flags, method: "id3", evidence: "ID3 text"))
            if !texts.isEmpty { passed.notes.append("ID3 text fields: \(texts.count).") }
        } else if kind == "flac" {
            let texts = CompressedAudio.flacCommentTexts(data)
            passed.findings.append(
                contentsOf: CompressedAudio.metaFindings(
                    texts, flags: flags, method: "flac-comment", evidence: "FLAC Vorbis comment"))
            if !texts.isEmpty { passed.notes.append("FLAC Vorbis comments: \(texts.count).") }
        } else {
            return passed
        }
        if stopOnFlag && passed.findings.contains(where: { $0.flagHit }) { return passed }
        let (pcm, note) = CompressedAudio.decodePCM(data, kind: kind)
        if !note.isEmpty { passed.notes.append(note) }
        guard let pcm else { return passed }
        if kind == "mp3" {
            passed.notes.append("MP3 PCM is the lossy decode. Sample LSB is not preserved by a normal encode.")
        }
        fillPCMFindings(&passed, pcm, flags: flags, deep: deep, stopOnFlag: stopOnFlag)
        return passed
    }

    /// `fill_pcm_findings`: LSB, tone bytes, exact-bin QR, and recognized letters for one PCM buffer.
    static func fillPCMFindings(
        _ passed: inout AudioPassResult, _ pcm: WavPCM, flags cre: FlagPattern, deep: Bool, stopOnFlag: Bool
    ) {
        if !passed.notes.contains(where: { $0.hasPrefix("Spectrogram still") }) {
            passed.notes.append(
                "Spectrogram still is magnitude. Letter OCR runs when tesseract is on PATH. "
                    + "Automated audio hits are PCM LSB, VSPEC1 tone bytes, a QR in frequency bins, "
                    + "LIST/INFO text, a bext description, an iXML note, and that OCR line.")
        }

        passed.findings.append(contentsOf: AudioLSB.findings(pcm, flags: cre, deep: deep, stopOnFlag: stopOnFlag))
        if stopOnFlag && passed.findings.contains(where: { $0.flagHit }) { return }

        let mag = AudioSpectrum.frameMagnitudes(pcm.firstChannel())

        if let tone = AudioSpectrum.extractTone(mag), !tone.isEmpty {
            let text = tone.utf8String() ?? tone.latin1String()
            let found = cre.findFlags(text)
            if !found.isEmpty || (text.pyIsPrintable && text.pyLen >= 4) {
                passed.findings.append(
                    HuntFinding(
                        family: "audio", method: "spectrogram-tone", confidence: found.isEmpty ? 0.8 : 0.97,
                        evidence: "VSPEC1 exact-bin bytes", text: text.pyPrefix(4096), flagHit: !found.isEmpty,
                        extra: AudioWav.flagsExtra(found)))
                if stopOnFlag && !found.isEmpty { return }
            }
        }

        for text in AudioSpectrum.extractQR(mag) {
            let found = cre.findFlags(text)
            if found.isEmpty { continue }
            passed.findings.append(
                HuntFinding(
                    family: "audio", method: "spectrogram-qr", confidence: 0.95,
                    evidence: "QR on exact-bin spectrogram", text: text.pyPrefix(4096), flagHit: true,
                    extra: AudioWav.flagsExtra(found)))
            if stopOnFlag { break }
        }

        if !(stopOnFlag && passed.findings.contains(where: { $0.flagHit })) {
            passed.findings.append(contentsOf: ocrFindings(mag, flags: cre))
        }
    }

    /// `_ocr_findings`: letters read off the magnitude still by the platform recognizer.
    private static func ocrFindings(_ mag: FrameMagnitudes?, flags cre: FlagPattern) -> [HuntFinding] {
        guard let recognize = Platform.hooks.recognizeText else { return [] }
        guard let image = AudioSpectrum.ocrImage(mag), let raw = recognize(image), !raw.isEmpty else { return [] }
        var view = String.UnicodeScalarView()
        for u in raw.unicodeScalars where u != " " && u != "\t" && u != "\r" && u != "\n" { view.append(u) }
        let found = cre.findFlags(String(view))
        if found.isEmpty { return [] }
        return [
            HuntFinding(
                family: "audio", method: "spectrogram-ocr", confidence: 0.9,
                evidence: "tesseract on the magnitude still", text: found[0].pyPrefix(4096), flagHit: true,
                extra: AudioWav.flagsExtra(found))
        ]
    }
}
