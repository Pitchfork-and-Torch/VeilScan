/// Shared pieces of the bzip2, xz, zip, and tar readers.

/// Same fields as `Inflate.Result`.
public struct CodecResult {
    /// Bytes produced before the stream ended, failed, or reached the cap.
    public var output: [UInt8]
    /// True when the stream ended cleanly and every check passed. Python `decompressor.eof`.
    public var finished: Bool
    /// True when the stream is damaged. Python raises `OSError` (bz2) or `LZMAError` (lzma).
    public var failed: Bool
    /// True when decoding stopped at `limit` with input left. Python `not eof and not needs_input`.
    public var overLimit: Bool
    /// Input bytes used so far. When `finished`, Python `unused_data` starts here.
    public var consumed: Int

    public init(output: [UInt8], finished: Bool, failed: Bool, overLimit: Bool, consumed: Int) {
        self.output = output
        self.finished = finished
        self.failed = failed
        self.overLimit = overLimit
        self.consumed = consumed
    }
}

public enum CodecError: Error, Equatable {
    /// The stream is damaged. Python `OSError("Invalid data stream")`, `LZMAError`, `zlib.error`.
    case corrupt
    /// `decompress` was called after the end of the stream. Python `EOFError`.
    case endOfStream
    /// The input ended inside the stream. Python `EOFError` from a file object.
    case truncated
    /// The stream needs a feature that is not available. Python `LZMAError` for an unknown filter.
    case unsupported
}

/// Growth schedule of the output buffer CPython hands to libbzip2 and liblzma
/// (`pycore_blocks_output_buffer.h`). The libraries see one block at a time, and a few
/// stopping rules depend on where a block ends.
struct OutputBlocks {
    private static let sizes: [Int] = [
        32 << 10, 64 << 10, 256 << 10, 1 << 20, 4 << 20, 8 << 20, 16 << 20, 16 << 20,
        32 << 20, 32 << 20, 32 << 20, 32 << 20, 64 << 20, 64 << 20, 128 << 20, 128 << 20,
        256 << 20,
    ]

    /// Python `max_length`; negative is unbounded.
    let maxLength: Int
    private(set) var allocated = 0
    private var blocks = 0

    init(maxLength: Int?) {
        self.maxLength = maxLength ?? -1
    }

    /// Size of the next block. Zero only for the first block of a zero `max_length`.
    mutating func next() -> Int {
        var size = blocks < OutputBlocks.sizes.count ? OutputBlocks.sizes[blocks] : OutputBlocks.sizes[OutputBlocks.sizes.count - 1]
        if maxLength >= 0 {
            size = Swift.min(size, maxLength - allocated)
        }
        allocated += size
        blocks += 1
        return size
    }
}

/// A member of an archive opened for reading. Port of the `read(n)` contract of the file
/// objects `zipfile` and `tarfile` return: up to `n` bytes, empty at the end, and a thrown
/// error where Python raises.
public protocol MemberStream: AnyObject {
    func read(_ n: Int) throws -> [UInt8]
}

/// Outcome of reading a member to its end under a byte cap.
public enum CappedRead {
    /// The whole member, no longer than the cap.
    case data([UInt8])
    /// The member holds more than the cap. Nothing is kept.
    case overLimit
    /// Python raised while reading.
    case failed
}

/// The read loop of `veilscan.hunt.archives._read_capped`: chunks of at most 64 KiB, stopping
/// one byte past `room`. The request sizes matter, because `zipfile` and `tarfile` decide
/// how far to read ahead from them.
public func readCapped(_ stream: MemberStream, room: Int) -> CappedRead {
    let chunk = 64 * 1024
    var parts: [UInt8] = []
    var total = 0
    while true {
        let piece: [UInt8]
        do {
            // An unlimited budget reports `Int.max` room; `room + 1` must not overflow.
            let want = room >= Int.max - chunk ? chunk : Swift.min(chunk, room + 1 - total)
            piece = try stream.read(want)
        } catch {
            return .failed
        }
        if piece.isEmpty { break }
        parts.append(contentsOf: piece)
        total += piece.count
        if total > room { return .overLimit }
    }
    return .data(parts)
}

/// A decompressor with the interface of Python `bz2.BZ2Decompressor` and
/// `lzma.LZMADecompressor`, bound to a buffer that is already in memory.
///
/// Python passes the input in chunks. Here each call names how far the input has been fed
/// (`upTo`, an offset into the whole buffer), which gives the same results at every step
/// without copying the chunks.
public protocol StreamDecompressor: AnyObject {
    /// True once the end of the stream was reached.
    var eof: Bool { get }
    /// False when a `maxLength` stop left fed input or pending output behind.
    var needsInput: Bool { get }
    /// Offset one past the last input byte the stream took. Python `unused_data` starts here.
    var position: Int { get }
    /// Python `decompress(chunk, max_length)`; nil is unbounded.
    func decompress(upTo watermark: Int, maxLength: Int?) throws -> [UInt8]
}

/// Port of CPython `io.BufferedReader.read(n)` for `n >= 0` over a raw `read(size)`.
///
/// `tarfile` and the compressed file classes read through this layer. It reads whole
/// 8192-byte blocks ahead of the request, so it decides which raw reads happen, and with
/// them where a damaged or short member raises.
final class PyBufferedReader: MemberStream {
    private static let bufferSize = 8192
    private let raw: (Int) throws -> [UInt8]
    private var buffer = [UInt8](repeating: 0, count: PyBufferedReader.bufferSize)
    private var pos = 0
    private var readEnd = 0

    init(raw: @escaping (Int) throws -> [UInt8]) {
        self.raw = raw
    }

    func read(_ n: Int) throws -> [UInt8] {
        let size = PyBufferedReader.bufferSize
        let ahead = readEnd - pos
        if n <= ahead {
            let out = Array(buffer[pos..<(pos + Swift.max(0, n))])
            pos += Swift.max(0, n)
            return out
        }
        var out = Array(buffer[pos..<readEnd])
        var remaining = n - ahead
        pos = 0
        readEnd = 0
        // Whole blocks go straight to the caller; the last partial block goes through the buffer.
        while remaining > 0 {
            let r = remaining & ~(size - 1)
            if r == 0 { break }
            let got = try raw(r)
            if got.isEmpty { return out }
            out.append(contentsOf: got)
            remaining -= got.count
        }
        while remaining > 0 && readEnd < size {
            let got = try raw(size - readEnd)
            if got.isEmpty { return out }
            buffer.replaceSubrange(readEnd..<(readEnd + got.count), with: got)
            readEnd += got.count
            let take = Swift.min(remaining, got.count)
            out.append(contentsOf: buffer[pos..<(pos + take)])
            pos += take
            remaining -= take
        }
        return out
    }
}

/// Port of CPython `_compression.DecompressReader` over `io.BytesIO(data)`: the reader
/// behind `bz2.BZ2File` and `lzma.LZMAFile`. It reads the file in 8192-byte blocks, starts
/// a new decompressor after each stream, and ignores trailing bytes only when the first
/// call on them fails.
final class DecompressedFile {
    private static let blockSize = 8192
    private let data: [UInt8]
    private let factory: (Int) -> StreamDecompressor
    private var engine: StreamDecompressor
    private var filePos = 0
    private var atEnd = false
    /// Offset after the last complete stream.
    private(set) var lastStreamEnd = 0

    init(data: [UInt8], factory: @escaping (Int) -> StreamDecompressor) {
        self.data = data
        self.factory = factory
        self.engine = factory(0)
    }

    /// `DecompressReader.read(size)` for `size > 0`.
    func read(_ size: Int) throws -> [UInt8] {
        if size <= 0 || atEnd { return [] }
        var out: [UInt8] = []
        while true {
            if engine.eof {
                lastStreamEnd = engine.position
                // `unused_data or fp.read(BUFFER_SIZE)`.
                var start = engine.position
                if start >= filePos {
                    if filePos >= data.count { break }
                    start = filePos
                    filePos = Swift.min(filePos + DecompressedFile.blockSize, data.count)
                }
                engine = factory(start)
                do {
                    out = try engine.decompress(upTo: filePos, maxLength: size)
                } catch CodecError.corrupt {
                    // Trailing data is not a valid stream; Python ignores it.
                    break
                }
            } else {
                if engine.needsInput {
                    if filePos >= data.count { throw CodecError.truncated }
                    filePos = Swift.min(filePos + DecompressedFile.blockSize, data.count)
                }
                out = try engine.decompress(upTo: filePos, maxLength: size)
            }
            if !out.isEmpty { break }
        }
        if out.isEmpty { atEnd = true }
        return out
    }

    /// The whole file (`read()`), or the `readCapped` loop when `limit` is set.
    func readResult(limit: Int?) -> CodecResult {
        var out: [UInt8] = []
        do {
            if let limit {
                let buffered = PyBufferedReader(raw: { [self] in try read($0) })
                let chunk = 64 * 1024
                while true {
                    let piece = try buffered.read(Swift.min(chunk, limit + 1 - out.count))
                    if piece.isEmpty { break }
                    out.append(contentsOf: piece)
                    if out.count > limit {
                        out.removeLast(out.count - limit)
                        return CodecResult(output: out, finished: false, failed: false, overLimit: true, consumed: lastStreamEnd)
                    }
                }
            } else {
                // `readall` asks for `sys.maxsize` bytes per call.
                while true {
                    let piece = try read(Int.max)
                    if piece.isEmpty { break }
                    out.append(contentsOf: piece)
                }
            }
        } catch {
            return CodecResult(output: [], finished: false, failed: true, overLimit: false, consumed: lastStreamEnd)
        }
        return CodecResult(output: out, finished: true, failed: false, overLimit: false, consumed: lastStreamEnd)
    }
}
