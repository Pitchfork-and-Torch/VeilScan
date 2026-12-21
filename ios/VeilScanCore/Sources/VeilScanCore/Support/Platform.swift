/// Interleaved PCM audio handed back by a platform decoder.
public struct PCMAudio: Sendable {
    /// Interleaved samples, `channels` per frame.
    public var samples: [Int16]
    public var channels: Int
    public var sampleRate: Int

    public init(samples: [Int16], channels: Int, sampleRate: Int) {
        self.samples = samples
        self.channels = channels
        self.sampleRate = sampleRate
    }
}

/// Optional on-device services. The engine runs without any of them; each one that is
/// missing turns into a named skip in the report, never a silent gap.
public struct PlatformHooks {
    /// Decode a still image this module does not read itself (HEIC, WebP, ...).
    public var decodeImage: (([UInt8]) -> DecodedImage?)?
    /// Decode up to `maxFrames` frames of an animated or multi-page image.
    public var decodeFrames: (([UInt8], _ maxFrames: Int) -> [DecodedImage])?
    /// Read QR symbols from a grayscale raster.
    public var readQRCodes: ((Raster) -> [String])?
    /// Read one line of printed text from a grayscale raster.
    public var recognizeText: ((Raster) -> String?)?
    /// Decode MP3 or FLAC to PCM. `kind` is "mp3" or "flac".
    public var decodeAudio: (([UInt8], _ kind: String) -> PCMAudio?)?

    public init() {}
}

public enum Platform {
    /// Set once at launch, before any engine call.
    public static var hooks = PlatformHooks()
}

/// Cancellation and progress for a long run.
public struct RunControl: Sendable {
    public var isCancelled: @Sendable () -> Bool
    public var progress: @Sendable (_ stage: String, _ fraction: Double?) -> Void

    public init(
        isCancelled: @escaping @Sendable () -> Bool = { false },
        progress: @escaping @Sendable (_ stage: String, _ fraction: Double?) -> Void = { _, _ in }
    ) {
        self.isCancelled = isCancelled
        self.progress = progress
    }

    public static let none = RunControl()
}

public enum VeilScanInfo {
    /// Version of the reference engine this port matches.
    public static let engineVersion = "3.1.0"
}
