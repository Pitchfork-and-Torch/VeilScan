import Foundation
import VeilScanCore

/// "wav", "flac", or "mp3" from the leading bytes, then from the file name.
private func audioKind(_ data: [UInt8], _ path: String) -> String {
    if data.count >= 12 && data.hasBytes([0x52, 0x49, 0x46, 0x46], at: 0) { return "wav" }
    if data.count >= 4 && data.hasBytes([0x66, 0x4C, 0x61, 0x43], at: 0) { return "flac" }
    return path.lowercased().hasSuffix(".flac") ? "flac" : "mp3"
}

private func audioPassJSON(_ path: String, kind: String?, deep: Bool, stopOnFlag: Bool) -> JSONValue {
    let data = readFile(path)
    let kind = kind ?? audioKind(data, path)
    let passed: AudioPassResult
    if kind == "wav" {
        passed = AudioHunt.run(data, flags: .default, deep: deep, stopOnFlag: stopOnFlag)
    } else {
        passed = AudioHunt.runCompressed(data, kind: kind, flags: .default, deep: deep, stopOnFlag: stopOnFlag)
    }
    var findings: [JSONValue] = []
    for finding in passed.findings {
        guard case .object(var object) = finding.toJSON() else { continue }
        object["id"] = nil
        findings.append(.object(object))
    }
    var out = JSONObject()
    out["kind"] = .string(kind)
    out["findings"] = .array(findings)
    out["notes"] = JSONValue(passed.notes)
    return .object(out)
}

private func flacJSON(_ path: String) -> JSONValue {
    guard let sound = FLACDecoder.decode(readFile(path)) else { return .null }
    var raw = [UInt8]()
    raw.reserveCapacity(sound.samples.count * 2)
    for s in sound.samples {
        let u = UInt16(bitPattern: s)
        raw.append(UInt8(u & 0xFF))
        raw.append(UInt8(u >> 8))
    }
    var out = JSONObject()
    out["channels"] = .int(sound.channels)
    out["sample_rate"] = .int(sound.sampleRate)
    out["samples"] = .int(sound.samples.count)
    out["sha256"] = .string(SHA256.hex(raw))
    return .object(out)
}

private func pgm(_ image: Raster) -> Data {
    var out = Data("P5\n\(image.width) \(image.height)\n255\n".utf8)
    out.append(contentsOf: image.pixels)
    return out
}

#if os(macOS) || os(Linux)
    /// The reference reader, for comparing results on a machine that has it: tesseract on PATH,
    /// one text line, the reference character whitelist.
    private func tesseractLine(_ image: Raster) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        var exe: String?
        for dir in path.split(separator: ":") {
            let candidate = String(dir) + "/tesseract"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                exe = candidate
                break
            }
        }
        guard let exe else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: exe)
        process.arguments = [
            "stdin", "stdout", "--psm", "7", "-c",
            "tessedit_char_whitelist=ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789{}-",
        ]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        input.fileHandleForWriting.write(pgm(image))
        try? input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 { return nil }
        return String(decoding: data, as: UTF8.self)
    }
#endif

/// The reference hunt reads spectrogram letters when tesseract is on PATH.
/// The command line does the same, so a hunt report matches `veilscan hunt`.
func installPathOCR() {
    #if os(macOS) || os(Linux)
        Platform.hooks.recognizeText = { image in tesseractLine(image) }
    #endif
}

/// Optional stand-ins for the platform services, so their call sites can be exercised here.
///
/// --tesseract            read spectrogram letters with tesseract from PATH
/// --ocr-dump FILE        write the image handed to the text reader as PGM
/// --mp3-pcm FILE         answer MP3 decode requests with this raw little-endian 16-bit PCM
/// --mp3-channels N, --mp3-rate N describe that PCM (default 1 and 44100)
private func installAudioHooks(_ options: [String: String]) {
    let dump = options["ocr-dump"]
    let useTesseract = options["tesseract"] != nil
    if dump != nil || useTesseract {
        Platform.hooks.recognizeText = { image in
            if let dump { _ = FileManager.default.createFile(atPath: dump, contents: pgm(image)) }
            #if os(macOS) || os(Linux)
                if useTesseract { return tesseractLine(image) }
            #endif
            return nil
        }
    }
    if let pcmPath = options["mp3-pcm"] {
        let channels = Int(options["mp3-channels"] ?? "1") ?? 1
        let rate = Int(options["mp3-rate"] ?? "44100") ?? 44100
        Platform.hooks.decodeAudio = { _, kind in
            guard kind == "mp3", let raw = FileManager.default.contents(atPath: pcmPath) else { return nil }
            let bytes = [UInt8](raw)
            var samples = [Int16](repeating: 0, count: bytes.count / 2)
            for i in 0..<samples.count {
                samples[i] = Int16(bitPattern: UInt16(bytes[2 * i]) | (UInt16(bytes[2 * i + 1]) << 8))
            }
            return PCMAudio(samples: samples, channels: channels, sampleRate: rate)
        }
    }
}

/// One file prints its object; several print one object keyed by path.
private func printPerFile(_ paths: [String], _ make: (String) -> JSONValue) {
    if paths.count == 1 {
        printJSON(make(paths[0]))
        return
    }
    var all = JSONObject()
    for path in paths { all[path] = make(path) }
    printJSON(.object(all), indent: nil)
}

let audioCommands: [String: CLICommand] = [
    // dev-audio FILE... [--kind wav|mp3|flac] [--deep] [--stop-on-flag]
    "dev-audio": { args in
        let (options, paths) = parseOptions(args, flags: ["deep", "stop-on-flag", "tesseract"])
        if paths.isEmpty { fail("usage: dev-audio FILE... [--kind wav|mp3|flac] [--deep] [--stop-on-flag]") }
        installAudioHooks(options)
        printPerFile(paths) { path in
            audioPassJSON(
                path, kind: options["kind"], deep: options["deep"] != nil, stopOnFlag: options["stop-on-flag"] != nil)
        }
    },
    // dev-flac FILE...: channel count, rate, and a digest of the little-endian 16-bit PCM.
    "dev-flac": { args in
        let (_, paths) = parseOptions(args)
        if paths.isEmpty { fail("usage: dev-flac FILE...") }
        printPerFile(paths, flacJSON)
    },
]
