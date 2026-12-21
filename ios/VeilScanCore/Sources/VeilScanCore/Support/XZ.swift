/// xz and LZMA decoders. Port of the liblzma 5.4.5 decoders, with the call semantics of
/// Python `lzma.LZMADecompressor`.
///
/// The hunt probes arbitrary byte ranges and reports what opens, so the stopping rules
/// follow the reference: the same streams are accepted and rejected, a stream cut short
/// yields the same readable part, and `max_length` stops at the same place.
public enum XZ {
    /// Python `lzma.LZMADecompressor().decompress(data, max_length=limit)`: one stream in
    /// the .xz, .lzma, or lzip container, with bytes after its end left unused (`consumed`
    /// marks where they start).
    ///
    /// The output never grows past `limit` bytes; nil is unbounded.
    public static func decode(_ data: [UInt8], limit: Int? = nil) -> CodecResult {
        let engine = LZMADecompressor(data)
        do {
            let out = try engine.decompress(upTo: data.count, maxLength: limit)
            return CodecResult(
                output: out,
                finished: engine.eof,
                failed: false,
                overLimit: !engine.eof && !engine.needsInput,
                consumed: engine.position
            )
        } catch {
            return CodecResult(output: [], finished: false, failed: true, overLimit: false, consumed: engine.position)
        }
    }

    /// Python `lzma.LZMAFile(io.BytesIO(data))` read to its end: every concatenated stream,
    /// with bytes after the last one ignored when they do not start a stream.
    ///
    /// With `limit`, the read follows `readCapped`: at most `limit` bytes are kept, and
    /// `overLimit` is set when the file holds more.
    public static func decodeFile(_ data: [UInt8], limit: Int? = nil) -> CodecResult {
        let file = DecompressedFile(data: data) { LZMADecompressor(data, start: $0) }
        return file.readResult(limit: limit)
    }
}

/// Python `lzma.LZMADecompressor` over a fixed buffer.
///
/// Python feeds the decompressor one chunk at a time. Here the whole input is in memory and
/// each call names how far the input has been "fed" (`upTo`), so a caller that mirrors
/// Python's chunked reads gets the same result at every step without copying.
public final class LZMADecompressor: StreamDecompressor {
    private let data: [UInt8]
    public private(set) var eof = false
    public private(set) var needsInput = true
    /// Offset one past the last input byte liblzma would have taken so far.
    public private(set) var position: Int

    private let coder: LZCoder
    /// `lzma_code` reports `LZMA_BUF_ERROR` on the second call in a row that moves nothing.
    private var allowBufError = false
    private var broken = false
    /// Stands in for the output pointer when the output block is empty.
    private let spare = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)

    /// `LZMADecompressor()` with `FORMAT_AUTO`: .xz, .lzma, or lzip, chosen by the first byte.
    public init(_ data: [UInt8], start: Int = 0) {
        self.data = data
        position = Swift.min(Swift.max(start, 0), data.count)
        coder = AutoCoder()
    }

    /// `LZMADecompressor(FORMAT_RAW, filters=[_decode_filter_properties(FILTER_LZMA1, props)])`:
    /// a bare LZMA1 stream that ends at its end marker. Nil where Python raises `LZMAError`
    /// for the properties.
    init?(rawLZMA1 data: [UInt8], start: Int, properties: ArraySlice<UInt8>) {
        guard properties.count == 5 else { return nil }
        let p = Array(properties)
        guard let (lc, lp, pb) = decodeLclppb(p[0]) else { return nil }
        let dictSize = UInt32(p[1]) | UInt32(p[2]) << 8 | UInt32(p[3]) << 16 | UInt32(p[4]) << 24
        self.data = data
        position = Swift.min(Swift.max(start, 0), data.count)
        coder = LZDecoder(
            lzma1: lc, lp, pb,
            dictSize: dictSize,
            uncompressedSize: LZMA1Core.unknownSize,
            allowEOPM: true
        )
    }

    deinit {
        spare.deallocate()
    }

    /// `decompress(data, max_length)` where `data` is the input between the previous `upTo`
    /// and this one. Throws `CodecError.corrupt` where Python raises `LZMAError`.
    public func decompress(upTo watermark: Int, maxLength: Int?) throws -> [UInt8] {
        if eof { throw CodecError.endOfStream }
        if broken { throw CodecError.corrupt }
        let fed = Swift.min(Swift.max(watermark, position), data.count)
        var blocks = OutputBlocks(maxLength: maxLength)
        var out = [UInt8](repeating: 0, count: blocks.next())
        var size = 0
        var failed = false

        withInput(data) { inp in
            // The loop of CPython `decompress_buf`: one `lzma_code` call per pass, each
            // with the rest of the current output block.
            while true {
                var inPos = position
                var outPos = size
                let outSize = out.count
                let ret = out.withUnsafeMutableBufferPointer { dst in
                    coder.code(inp, &inPos, fed, dst.baseAddress ?? spare, &outPos, outSize)
                }
                let moved = inPos != position || outPos != size
                position = inPos
                size = outPos

                var bufError = false
                switch ret {
                case .ok:
                    if moved {
                        allowBufError = false
                    } else if allowBufError {
                        bufError = true
                    } else {
                        allowBufError = true
                    }
                case .info:
                    allowBufError = false
                case .streamEnd, .error:
                    break
                }
                let availIn = fed - position
                let availOut = outSize - size
                // A call that moves nothing is fine when the input is spent and there is room.
                if ret == .error || (bufError && !(availIn == 0 && availOut > 0)) {
                    failed = true
                    return
                }
                if ret == .streamEnd {
                    eof = true
                    return
                }
                if availOut == 0 {
                    if size == blocks.maxLength { return }
                    out.append(contentsOf: repeatElement(0, count: blocks.next()))
                } else if availIn == 0 {
                    return
                }
            }
        }
        if failed {
            broken = true
            throw CodecError.corrupt
        }
        let room = out.count - size
        out.removeLast(room)
        if eof {
            needsInput = false
        } else if fed == position {
            // Spent input with a full block: liblzma may still hold bytes it could not write.
            needsInput = room != 0
        } else {
            needsInput = false
        }
        return out
    }
}

/// The LZMA header of a zip member (method 14) in front of a raw LZMA1 stream. Port of
/// `zipfile.LZMADecompressor`.
final class ZipLZMADecompressor: StreamDecompressor {
    private let data: [UInt8]
    private let start: Int
    private var inner: LZMADecompressor?
    private var fed: Int

    init(_ data: [UInt8], start: Int) {
        self.data = data
        self.start = Swift.min(Swift.max(start, 0), data.count)
        fed = self.start
    }

    var eof: Bool { inner?.eof ?? false }
    /// True while the header is still being collected.
    var needsInput: Bool { inner?.needsInput ?? true }
    var position: Int { inner?.position ?? fed }

    func decompress(upTo watermark: Int, maxLength: Int?) throws -> [UInt8] {
        if let inner {
            return try inner.decompress(upTo: watermark, maxLength: maxLength)
        }
        fed = Swift.min(Swift.max(watermark, fed), data.count)
        // Two version bytes, the size of the properties, the properties, then the stream.
        let have = fed - start
        if have <= 4 { return [] }
        let psize = Int(data[start + 2]) | Int(data[start + 3]) << 8
        if have <= 4 + psize { return [] }
        let props = data[(start + 4)..<(start + 4 + psize)]
        guard let engine = LZMADecompressor(rawLZMA1: data, start: start + 4 + psize, properties: props) else {
            throw CodecError.corrupt
        }
        inner = engine
        return try engine.decompress(upTo: fed, maxLength: maxLength)
    }
}

// MARK: - Coder plumbing

/// What a liblzma coder returns. `info` stands for `LZMA_NO_CHECK` and `LZMA_GET_CHECK`,
/// which Python treats like `LZMA_OK`; every error code maps to `LZMAError`.
private enum LZRet {
    case ok, streamEnd, info, error
}

/// The whole input buffer. Coders are told separately how far they may read.
private struct LZIn {
    let base: UnsafePointer<UInt8>
    let count: Int
}

/// One link of a liblzma coder chain: read `inp[inPos..<inSize]`, write `out[outPos..<outSize]`.
private protocol LZCoder: AnyObject {
    func code(
        _ inp: LZIn, _ inPos: inout Int, _ inSize: Int,
        _ out: UnsafeMutablePointer<UInt8>, _ outPos: inout Int, _ outSize: Int
    ) -> LZRet
}

private func withInput<R>(_ data: [UInt8], _ body: (LZIn) -> R) -> R {
    if data.isEmpty {
        var zero: UInt8 = 0
        return withUnsafePointer(to: &zero) { body(LZIn(base: $0, count: 0)) }
    }
    return data.withUnsafeBufferPointer { body(LZIn(base: $0.baseAddress!, count: $0.count)) }
}

/// `lzma_bufcpy` from the input into a small header buffer.
private func collect(
    _ inp: LZIn, _ inPos: inout Int, _ inSize: Int,
    _ buffer: inout [UInt8], _ pos: inout Int, _ want: Int
) {
    let n = Swift.min(inSize - inPos, want - pos)
    if n <= 0 { return }
    for i in 0..<n {
        buffer[pos + i] = inp.base[inPos + i]
    }
    inPos += n
    pos += n
}

private func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
    UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
}

private func le64(_ b: [UInt8], _ i: Int) -> UInt64 {
    UInt64(le32(b, i)) | UInt64(le32(b, i + 4)) << 32
}

private func crc32(_ b: [UInt8], _ from: Int, _ to: Int) -> UInt32 {
    CRC32.checksum(b[from..<to])
}

/// `lzma_lzma_lclppb_decode`: nil for a byte that names no valid lc/lp/pb.
private func decodeLclppb(_ byte: UInt8) -> (Int, Int, Int)? {
    if Int(byte) > (4 * 5 + 4) * 9 + 8 { return nil }
    let pb = Int(byte) / 45
    let rest = Int(byte) - pb * 45
    let lp = rest / 9
    let lc = rest - lp * 9
    if lc + lp > 4 { return nil }
    return (lc, lp, pb)
}

private let vliMax = UInt64.max / 2
private let vliUnknown = UInt64.max

/// `lzma_vli_decode` in single-call mode. Nil where it returns an error.
private func decodeVLI(_ b: [UInt8], _ pos: inout Int, _ end: Int) -> UInt64? {
    var value: UInt64 = 0
    var count = 0
    while pos < end {
        let byte = b[pos]
        pos += 1
        value += UInt64(byte & 0x7F) << UInt64(count * 7)
        count += 1
        if byte & 0x80 == 0 {
            if byte == 0 && count > 1 { return nil }
            return value
        }
        if count == 9 { return nil }
    }
    return nil
}

/// `lzma_vli_size`.
private func vliSize(_ value: UInt64) -> UInt64 {
    if value > vliMax { return 0 }
    var v = value
    var n: UInt64 = 0
    repeat {
        v >>= 7
        n += 1
    } while v != 0
    return n
}

private func ceil4(_ v: UInt64) -> UInt64 {
    (v &+ 3) & ~UInt64(3)
}

// MARK: - Integrity checks

private enum CRC64 {
    /// Four 256-entry tables for the ECMA-182 polynomial, reflected.
    static let table: [UInt64] = {
        var t = [UInt64](repeating: 0, count: 4 * 256)
        for b in 0..<256 {
            var r = UInt64(b)
            for _ in 0..<8 {
                r = r & 1 != 0 ? (r >> 1) ^ 0xC96C_5795_D787_0F42 : r >> 1
            }
            t[b] = r
        }
        for s in 1..<4 {
            for b in 0..<256 {
                let prev = t[(s - 1) * 256 + b]
                t[s * 256 + b] = t[Int(prev & 0xFF)] ^ (prev >> 8)
            }
        }
        return t
    }()

    static func update(_ seed: UInt64, _ p: UnsafePointer<UInt8>, _ count: Int) -> UInt64 {
        var crc = ~seed
        table.withUnsafeBufferPointer { t in
            var i = 0
            while i + 4 <= count {
                let word = UInt32(p[i]) | UInt32(p[i + 1]) << 8 | UInt32(p[i + 2]) << 16 | UInt32(p[i + 3]) << 24
                let tmp = UInt32(truncatingIfNeeded: crc) ^ word
                crc = t[768 + Int(tmp & 0xFF)]
                    ^ t[512 + Int((tmp >> 8) & 0xFF)]
                    ^ (crc >> 32)
                    ^ t[256 + Int((tmp >> 16) & 0xFF)]
                    ^ t[Int(tmp >> 24)]
                i += 4
            }
            while i < count {
                crc = t[Int((crc ^ UInt64(p[i])) & 0xFF)] ^ (crc >> 8)
                i += 1
            }
        }
        return ~crc
    }
}

/// `lzma_check_state` for the check types of the .xz format.
private struct BlockCheck {
    let id: Int
    private var crc32: UInt32 = 0
    private var crc64: UInt64 = 0
    private var sha = SHA256()
    private(set) var digest: [UInt8] = []

    init(id: Int) {
        self.id = id
    }

    /// `lzma_check_size`.
    static func size(_ id: Int) -> Int {
        [0, 4, 4, 4, 8, 8, 8, 16, 16, 16, 32, 32, 32, 64, 64, 64][id]
    }

    /// CRC32, CRC64, and SHA-256 are verified. A block with another check ID is read
    /// without verifying it, as liblzma does.
    var verified: Bool { id == 1 || id == 4 || id == 10 }

    mutating func update(_ p: UnsafePointer<UInt8>, _ count: Int) {
        switch id {
        case 1: crc32 = CRC32.checksum(UnsafeBufferPointer(start: p, count: count), seed: crc32)
        case 4: crc64 = CRC64.update(crc64, p, count)
        case 10: sha.update(UnsafeBufferPointer(start: p, count: count))
        default: break
        }
    }

    mutating func finish() {
        switch id {
        case 1: digest = (0..<4).map { UInt8(truncatingIfNeeded: crc32 >> UInt32($0 * 8)) }
        case 4: digest = (0..<8).map { UInt8(truncatingIfNeeded: crc64 >> UInt64($0 * 8)) }
        case 10: digest = sha.finalize()
        default: break
        }
    }
}

// MARK: - Container formats

/// `auto_decoder.c`: picks the container from the first byte.
private final class AutoCoder: LZCoder {
    private var next: LZCoder?

    func code(
        _ inp: LZIn, _ inPos: inout Int, _ inSize: Int,
        _ out: UnsafeMutablePointer<UInt8>, _ outPos: inout Int, _ outSize: Int
    ) -> LZRet {
        if next == nil {
            if inPos >= inSize { return .ok }
            switch inp.base[inPos] {
            case 0xFD:
                next = StreamCoder()
            case 0x4C:
                next = LzipCoder()
            default:
                next = AloneCoder()
                return .info
            }
        }
        return next!.code(inp, &inPos, inSize, out, &outPos, outSize)
    }
}

/// `alone_decoder.c`: the legacy .lzma container, in the strict mode the auto decoder uses.
private final class AloneCoder: LZCoder {
    private enum Seq { case properties, dictionarySize, uncompressedSize, coderInit, code }
    private var sequence = Seq.properties
    private var pos = 0
    private var lc = 0
    private var lp = 0
    private var pb = 0
    private var dictSize: UInt32 = 0
    private var uncompressedSize: UInt64 = 0
    private var next: LZDecoder?

    func code(
        _ inp: LZIn, _ inPos: inout Int, _ inSize: Int,
        _ out: UnsafeMutablePointer<UInt8>, _ outPos: inout Int, _ outSize: Int
    ) -> LZRet {
        while outPos < outSize && (sequence == .code || inPos < inSize) {
            switch sequence {
            case .properties:
                guard let (c, l, p) = decodeLclppb(inp.base[inPos]) else { return .error }
                (lc, lp, pb) = (c, l, p)
                sequence = .dictionarySize
                inPos += 1
            case .dictionarySize:
                dictSize |= UInt32(inp.base[inPos]) << UInt32(pos * 8)
                pos += 1
                if pos == 4 {
                    // Only the sizes 2^n and 2^n + 2^(n-1) are taken for a real header.
                    if dictSize != UInt32.max {
                        var d = dictSize &- 1
                        d |= d >> 2
                        d |= d >> 3
                        d |= d >> 4
                        d |= d >> 8
                        d |= d >> 16
                        d = d &+ 1
                        if d != dictSize { return .error }
                    }
                    pos = 0
                    sequence = .uncompressedSize
                }
                inPos += 1
            case .uncompressedSize:
                uncompressedSize |= UInt64(inp.base[inPos]) << UInt64(pos * 8)
                inPos += 1
                pos += 1
                if pos < 8 { break }
                if uncompressedSize != vliUnknown && uncompressedSize >= (1 << 38) { return .error }
                pos = 0
                sequence = .coderInit
                fallthrough
            case .coderInit:
                next = LZDecoder(
                    lzma1: lc, lp, pb,
                    dictSize: dictSize,
                    uncompressedSize: uncompressedSize,
                    allowEOPM: true
                )
                sequence = .code
            case .code:
                return next!.code(inp, &inPos, inSize, out, &outPos, outSize)
            }
        }
        return .ok
    }
}

/// `lzip_decoder.c`: one lzip member.
private final class LzipCoder: LZCoder {
    private enum Seq { case idString, version, dictSize, coderInit, lzmaStream, memberFooter }
    private static let magic: [UInt8] = [0x4C, 0x5A, 0x49, 0x50]
    private var sequence = Seq.idString
    private var version: UInt8 = 0
    private var crc: UInt32 = 0
    private var uncompressedSize: UInt64 = 0
    private var memberSize: UInt64 = 0
    private var dictSize: UInt32 = 0
    private var pos = 0
    private var buffer = [UInt8](repeating: 0, count: 20)
    private var lzma: LZDecoder?

    func code(
        _ inp: LZIn, _ inPos: inout Int, _ inSize: Int,
        _ out: UnsafeMutablePointer<UInt8>, _ outPos: inout Int, _ outSize: Int
    ) -> LZRet {
        while true {
            switch sequence {
            case .idString:
                while pos < 4 {
                    if inPos >= inSize { return .ok }
                    if inp.base[inPos] != LzipCoder.magic[pos] { return .error }
                    inPos += 1
                    pos += 1
                }
                pos = 0
                crc = 0
                uncompressedSize = 0
                memberSize = 4
                sequence = .version
            case .version:
                if inPos >= inSize { return .ok }
                version = inp.base[inPos]
                inPos += 1
                if version > 1 { return .error }
                memberSize += 1
                sequence = .dictSize
                return .info
            case .dictSize:
                if inPos >= inSize { return .ok }
                let ds = UInt32(inp.base[inPos])
                inPos += 1
                memberSize += 1
                let b2log = ds & 0x1F
                let fracnum = ds >> 5
                if b2log < 12 || b2log > 29 || (b2log == 12 && fracnum > 0) { return .error }
                dictSize = (UInt32(1) << b2log) - (fracnum << (b2log - 4))
                sequence = .coderInit
            case .coderInit:
                lzma = LZDecoder(
                    lzma1: 3, 0, 2,
                    dictSize: dictSize,
                    uncompressedSize: LZMA1Core.unknownSize,
                    allowEOPM: true
                )
                crc = 0
                sequence = .lzmaStream
            case .lzmaStream:
                let inStart = inPos
                let outStart = outPos
                let ret = lzma!.code(inp, &inPos, inSize, out, &outPos, outSize)
                let outUsed = outPos - outStart
                memberSize += UInt64(inPos - inStart)
                uncompressedSize += UInt64(outUsed)
                if outUsed > 0 {
                    crc = CRC32.checksum(UnsafeBufferPointer(start: UnsafePointer(out + outStart), count: outUsed), seed: crc)
                }
                if ret != .streamEnd { return ret }
                sequence = .memberFooter
            case .memberFooter:
                let footerSize = version == 0 ? 12 : 20
                collect(inp, &inPos, inSize, &buffer, &pos, footerSize)
                if pos < footerSize { return .ok }
                pos = 0
                memberSize += UInt64(footerSize)
                if crc != le32(buffer, 0) { return .error }
                if uncompressedSize != le64(buffer, 4) { return .error }
                if version > 0 && memberSize != le64(buffer, 12) { return .error }
                return .streamEnd
            }
        }
    }
}

/// `index_hash.c`: checks the Index of a stream against the blocks that were decoded,
/// without keeping the list of blocks.
private struct IndexHash {
    private struct Info {
        var blocksSize: UInt64 = 0
        var uncompressedSize: UInt64 = 0
        var count: UInt64 = 0
        var indexListSize: UInt64 = 0
        var sha = SHA256()

        mutating func append(_ unpadded: UInt64, _ uncompressed: UInt64) {
            blocksSize = blocksSize &+ ceil4(unpadded)
            uncompressedSize = uncompressedSize &+ uncompressed
            indexListSize = indexListSize &+ vliSize(unpadded) &+ vliSize(uncompressed)
            count += 1
            var raw = [UInt8](repeating: 0, count: 16)
            for i in 0..<8 {
                raw[i] = UInt8(truncatingIfNeeded: unpadded >> UInt64(i * 8))
                raw[8 + i] = UInt8(truncatingIfNeeded: uncompressed >> UInt64(i * 8))
            }
            sha.update(raw)
        }
    }

    private enum Seq { case block, count, unpadded, uncompressed, paddingInit, padding, crc32 }
    private var sequence = Seq.block
    private var blocks = Info()
    private var records = Info()
    private var remaining: UInt64 = 0
    private var unpaddedSize: UInt64 = 0
    private var uncompressedSize: UInt64 = 0
    private var pos = 0
    private var crc: UInt32 = 0
    /// State of the multi-call `lzma_vli_decode`.
    private var vli: UInt64 = 0
    private var vliPos = 0

    private static let unpaddedMin: UInt64 = 5
    private static let unpaddedMax: UInt64 = vliMax & ~UInt64(3)
    private static let backwardMax: UInt64 = 1 << 34

    /// `lzma_index_hash_size`: the size of the Index field these blocks need.
    var indexSize: UInt64 {
        ceil4(1 + vliSize(blocks.count) + blocks.indexListSize + 4)
    }

    /// `lzma_index_hash_append`. False where it returns an error.
    mutating func append(unpadded: UInt64, uncompressed: UInt64) -> Bool {
        if sequence != .block || unpadded < IndexHash.unpaddedMin || unpadded > IndexHash.unpaddedMax
            || uncompressed > vliMax {
            return false
        }
        blocks.append(unpadded, uncompressed)
        if blocks.blocksSize > vliMax || blocks.uncompressedSize > vliMax || indexSize > IndexHash.backwardMax
            || 12 + blocks.blocksSize + indexSize + 12 > vliMax {
            return false
        }
        return true
    }

    /// One step of the multi-call `lzma_vli_decode`: nil while more input is needed.
    private mutating func nextVLI(_ inp: LZIn, _ inPos: inout Int, _ inSize: Int) -> Result<UInt64?, CodecError> {
        if vliPos == 0 { vli = 0 }
        while inPos < inSize {
            let byte = inp.base[inPos]
            inPos += 1
            vli += UInt64(byte & 0x7F) << UInt64(vliPos * 7)
            vliPos += 1
            if byte & 0x80 == 0 {
                if byte == 0 && vliPos > 1 { return .failure(.corrupt) }
                vliPos = 0
                return .success(vli)
            }
            if vliPos == 9 { return .failure(.corrupt) }
        }
        return .success(nil)
    }

    /// `lzma_index_hash_decode`. The caller guarantees `inPos < inSize`.
    mutating func decode(_ inp: LZIn, _ inPos: inout Int, _ inSize: Int) -> LZRet {
        let inStart = inPos
        loop: while inPos < inSize {
            switch sequence {
            case .block:
                let byte = inp.base[inPos]
                inPos += 1
                if byte != 0 { return .error }
                sequence = .count
            case .count:
                switch nextVLI(inp, &inPos, inSize) {
                case .failure: return .error
                case .success(nil): break loop
                case .success(let value?):
                    remaining = value
                    if remaining != blocks.count { return .error }
                    sequence = remaining == 0 ? .paddingInit : .unpadded
                }
            case .unpadded:
                switch nextVLI(inp, &inPos, inSize) {
                case .failure: return .error
                case .success(nil): break loop
                case .success(let value?):
                    unpaddedSize = value
                    if unpaddedSize < IndexHash.unpaddedMin || unpaddedSize > IndexHash.unpaddedMax { return .error }
                    sequence = .uncompressed
                }
            case .uncompressed:
                switch nextVLI(inp, &inPos, inSize) {
                case .failure: return .error
                case .success(nil): break loop
                case .success(let value?):
                    uncompressedSize = value
                    records.append(unpaddedSize, uncompressedSize)
                    if blocks.blocksSize < records.blocksSize
                        || blocks.uncompressedSize < records.uncompressedSize
                        || blocks.indexListSize < records.indexListSize {
                        return .error
                    }
                    remaining -= 1
                    sequence = remaining == 0 ? .paddingInit : .unpadded
                }
            case .paddingInit:
                let unpaddedIndex = 1 + vliSize(records.count) + records.indexListSize + 4
                pos = Int((4 &- unpaddedIndex) & 3)
                sequence = .padding
            case .padding:
                if pos > 0 {
                    pos -= 1
                    let byte = inp.base[inPos]
                    inPos += 1
                    if byte != 0 { return .error }
                    break
                }
                if blocks.blocksSize != records.blocksSize
                    || blocks.uncompressedSize != records.uncompressedSize
                    || blocks.indexListSize != records.indexListSize {
                    return .error
                }
                if blocks.sha.finalize() != records.sha.finalize() { return .error }
                crc = CRC32.checksum(UnsafeBufferPointer(start: inp.base + inStart, count: inPos - inStart), seed: crc)
                sequence = .crc32
                fallthrough
            case .crc32:
                repeat {
                    if inPos == inSize { return .ok }
                    let byte = inp.base[inPos]
                    inPos += 1
                    if UInt8(truncatingIfNeeded: crc >> UInt32(pos * 8)) != byte { return .error }
                    pos += 1
                } while pos < 4
                return .streamEnd
            }
        }
        let used = inPos - inStart
        if used > 0 {
            crc = CRC32.checksum(UnsafeBufferPointer(start: inp.base + inStart, count: used), seed: crc)
        }
        return .ok
    }
}

/// `stream_decoder.c`: one .xz stream, from its header to its footer.
private final class StreamCoder: LZCoder {
    private enum Seq { case streamHeader, blockHeader, blockInit, blockRun, index, streamFooter }
    private static let headerSize = 12
    private var sequence = Seq.streamHeader
    private var block: BlockCoder?
    private var blockHeaderSize = 0
    private var check = 0
    private var indexHash = IndexHash()
    private var pos = 0
    private var buffer = [UInt8](repeating: 0, count: 1024)

    func code(
        _ inp: LZIn, _ inPos: inout Int, _ inSize: Int,
        _ out: UnsafeMutablePointer<UInt8>, _ outPos: inout Int, _ outSize: Int
    ) -> LZRet {
        while true {
            switch sequence {
            case .streamHeader:
                collect(inp, &inPos, inSize, &buffer, &pos, StreamCoder.headerSize)
                if pos < StreamCoder.headerSize { return .ok }
                pos = 0
                if !buffer.hasBytes([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00], at: 0) { return .error }
                if crc32(buffer, 6, 8) != le32(buffer, 8) { return .error }
                if buffer[6] != 0 || buffer[7] & 0xF0 != 0 { return .error }
                check = Int(buffer[7] & 0x0F)
                sequence = .blockHeader
                // liblzma stops here to name the check type.
                return .info
            case .blockHeader:
                if inPos >= inSize { return .ok }
                if pos == 0 {
                    // A zero byte in place of a block header starts the Index.
                    if inp.base[inPos] == 0 {
                        sequence = .index
                        continue
                    }
                    blockHeaderSize = (Int(inp.base[inPos]) + 1) * 4
                }
                collect(inp, &inPos, inSize, &buffer, &pos, blockHeaderSize)
                if pos < blockHeaderSize { return .ok }
                pos = 0
                sequence = .blockInit
            case .blockInit:
                guard let coder = BlockCoder(header: buffer, headerSize: blockHeaderSize, check: check) else {
                    return .error
                }
                block = coder
                sequence = .blockRun
            case .blockRun:
                let coder = block!
                let ret = coder.code(inp, &inPos, inSize, out, &outPos, outSize)
                if ret != .streamEnd { return ret }
                if !indexHash.append(unpadded: coder.unpaddedSize, uncompressed: coder.uncompressedSize) {
                    return .error
                }
                block = nil
                sequence = .blockHeader
            case .index:
                if inPos >= inSize { return .ok }
                let ret = indexHash.decode(inp, &inPos, inSize)
                if ret != .streamEnd { return ret }
                sequence = .streamFooter
            case .streamFooter:
                collect(inp, &inPos, inSize, &buffer, &pos, StreamCoder.headerSize)
                if pos < StreamCoder.headerSize { return .ok }
                pos = 0
                if buffer[10] != 0x59 || buffer[11] != 0x5A { return .error }
                if crc32(buffer, 4, 10) != le32(buffer, 0) { return .error }
                if buffer[8] != 0 || buffer[9] & 0xF0 != 0 { return .error }
                let backwardSize = (UInt64(le32(buffer, 4)) + 1) * 4
                if indexHash.indexSize != backwardSize { return .error }
                if Int(buffer[9] & 0x0F) != check { return .error }
                return .streamEnd
            }
        }
    }
}

/// `block_header_decoder.c` and `block_decoder.c`: one block of an .xz stream.
private final class BlockCoder: LZCoder {
    private enum Seq { case code, padding, check }
    private enum Filter {
        case lzma2(dictSize: UInt32)
        case bcj(kind: BCJ.Kind, start: UInt32)
        case delta(distance: Int)
    }

    private var sequence = Seq.code
    private var next: LZCoder
    private let headerSize: Int
    /// Sizes from the block header, `vliUnknown` when absent. Set to the real sizes at the
    /// end of the block data.
    private var declaredCompressed: UInt64
    private var declaredUncompressed: UInt64
    private var compressedSize: UInt64 = 0
    private(set) var uncompressedSize: UInt64 = 0
    private let compressedLimit: UInt64
    private let uncompressedLimit: UInt64
    private var check: BlockCheck
    private var checkPos = 0
    private var rawCheck = [UInt8](repeating: 0, count: 64)

    /// `lzma_block_unpadded_size` once the block has ended; zero where liblzma has no answer.
    var unpaddedSize: UInt64 {
        if declaredCompressed == 0 || declaredCompressed > vliMax { return 0 }
        let size = declaredCompressed + UInt64(headerSize) + UInt64(BlockCheck.size(check.id))
        return size > (vliMax & ~UInt64(3)) ? 0 : size
    }

    /// Nil where `lzma_block_header_decode` or the filter chain setup fails.
    init?(header: [UInt8], headerSize: Int, check checkID: Int) {
        self.headerSize = headerSize
        let end = headerSize - 4
        if crc32(header, 0, end) != le32(header, end) { return nil }
        if header[1] & 0x3C != 0 { return nil }
        var pos = 2
        let checkSize = UInt64(BlockCheck.size(checkID))
        if header[1] & 0x40 != 0 {
            guard let size = decodeVLI(header, &pos, end) else { return nil }
            if size == 0 || size + UInt64(headerSize) + checkSize > (vliMax & ~UInt64(3)) { return nil }
            declaredCompressed = size
        } else {
            declaredCompressed = vliUnknown
        }
        if header[1] & 0x80 != 0 {
            guard let size = decodeVLI(header, &pos, end) else { return nil }
            declaredUncompressed = size
        } else {
            declaredUncompressed = vliUnknown
        }

        var filters: [Filter] = []
        for _ in 0..<(Int(header[1] & 3) + 1) {
            guard let id = decodeVLI(header, &pos, end), id < (1 << 62) else { return nil }
            guard let propsSize = decodeVLI(header, &pos, end), UInt64(end - pos) >= propsSize else { return nil }
            let size = Int(propsSize)
            switch id {
            case 0x21:
                if size != 1 || header[pos] > 40 { return nil }
                let b = UInt32(header[pos])
                filters.append(.lzma2(dictSize: b == 40 ? UInt32.max : (2 | (b & 1)) << (b / 2 + 11)))
            case 0x03:
                if size != 1 { return nil }
                filters.append(.delta(distance: Int(header[pos]) + 1))
            case 0x04...0x0A:
                guard let kind = BCJ.Kind(rawValue: Int(id)) else { return nil }
                if size != 0 && size != 4 { return nil }
                filters.append(.bcj(kind: kind, start: size == 4 ? le32(header, pos) : 0))
            default:
                return nil
            }
            pos += size
        }
        while pos < end {
            if header[pos] != 0 { return nil }
            pos += 1
        }

        // `lzma_validate_chain`: LZMA2 last, only BCJ and delta filters in front of it.
        guard case .lzma2(let dictSize)? = filters.last else { return nil }
        var chain: LZCoder = LZDecoder(lzma2DictSize: dictSize)
        for filter in filters.dropLast().reversed() {
            switch filter {
            case .lzma2:
                return nil
            case .delta(let distance):
                chain = DeltaCoder(distance: distance, next: chain)
            case .bcj(let kind, let start):
                guard let coder = BCJ(kind: kind, start: start, next: chain) else { return nil }
                chain = coder
            }
        }
        next = chain

        compressedLimit = declaredCompressed == vliUnknown
            ? (vliMax & ~UInt64(3)) - UInt64(headerSize) - checkSize
            : declaredCompressed
        uncompressedLimit = declaredUncompressed == vliUnknown ? vliMax : declaredUncompressed
        check = BlockCheck(id: checkID)
    }

    func code(
        _ inp: LZIn, _ inPos: inout Int, _ inSize: Int,
        _ out: UnsafeMutablePointer<UInt8>, _ outPos: inout Int, _ outSize: Int
    ) -> LZRet {
        switch sequence {
        case .code:
            let inStart = inPos
            let outStart = outPos
            let inStop = inPos + Int(Swift.min(UInt64(inSize - inPos), compressedLimit - compressedSize))
            let outStop = outPos + Int(Swift.min(UInt64(outSize - outPos), uncompressedLimit - uncompressedSize))
            let ret = next.code(inp, &inPos, inStop, out, &outPos, outStop)
            let outUsed = outPos - outStart
            compressedSize += UInt64(inPos - inStart)
            uncompressedSize += UInt64(outUsed)
            if ret == .ok {
                // The filters want more than the header promised.
                let compDone = compressedSize == declaredCompressed
                let uncompDone = uncompressedSize == declaredUncompressed
                if compDone && uncompDone { return .error }
                if compDone && outPos < outSize { return .error }
                if uncompDone && inPos < inSize { return .error }
            }
            if outUsed > 0 {
                check.update(UnsafePointer(out + outStart), outUsed)
            }
            if ret != .streamEnd { return ret }
            if declaredCompressed != vliUnknown && declaredCompressed != compressedSize { return .error }
            if declaredUncompressed != vliUnknown && declaredUncompressed != uncompressedSize { return .error }
            declaredCompressed = compressedSize
            declaredUncompressed = uncompressedSize
            sequence = .padding
            fallthrough
        case .padding:
            while compressedSize & 3 != 0 {
                if inPos >= inSize { return .ok }
                compressedSize += 1
                let byte = inp.base[inPos]
                inPos += 1
                if byte != 0 { return .error }
            }
            if check.id == 0 { return .streamEnd }
            check.finish()
            sequence = .check
            fallthrough
        case .check:
            let size = BlockCheck.size(check.id)
            collect(inp, &inPos, inSize, &rawCheck, &checkPos, size)
            if checkPos < size { return .ok }
            if check.verified && Array(rawCheck[..<size]) != check.digest { return .error }
            return .streamEnd
        }
    }
}

// MARK: - Filters

/// `delta_decoder.c`.
private final class DeltaCoder: LZCoder {
    private let distance: Int
    private let next: LZCoder
    private var history = [UInt8](repeating: 0, count: 256)
    private var pos: UInt8 = 0

    init(distance: Int, next: LZCoder) {
        self.distance = distance
        self.next = next
    }

    func code(
        _ inp: LZIn, _ inPos: inout Int, _ inSize: Int,
        _ out: UnsafeMutablePointer<UInt8>, _ outPos: inout Int, _ outSize: Int
    ) -> LZRet {
        let outStart = outPos
        let ret = next.code(inp, &inPos, inSize, out, &outPos, outSize)
        let count = outPos - outStart
        if count > 0 {
            let buffer = out + outStart
            var p = pos
            history.withUnsafeMutableBufferPointer { h in
                for i in 0..<count {
                    let value = buffer[i] &+ h[(distance + Int(p)) & 0xFF]
                    buffer[i] = value
                    h[Int(p)] = value
                    p = p &- 1
                }
            }
            pos = p
        }
        return ret
    }
}

/// `simple_coder.c` with the branch converters of `simple/*.c`.
private final class BCJ: LZCoder {
    enum Kind: Int {
        case x86 = 0x04, powerpc = 0x05, ia64 = 0x06, arm = 0x07, armthumb = 0x08, sparc = 0x09, arm64 = 0x0A

        /// Bytes the converter may leave unconverted, and the alignment of the start offset.
        var lookahead: (unfilteredMax: Int, alignment: UInt32) {
            switch self {
            case .x86: return (5, 1)
            case .powerpc, .arm, .sparc, .arm64: return (4, 4)
            case .ia64: return (16, 16)
            case .armthumb: return (4, 2)
            }
        }
    }

    private let kind: Kind
    private let next: LZCoder
    private var endWasReached = false
    private var nowPos: UInt32
    private let allocated: Int
    private var pos = 0
    private var filtered = 0
    private var size = 0
    private let buffer: UnsafeMutablePointer<UInt8>
    private var prevMask: UInt32 = 0
    private var prevPos: UInt32 = UInt32(bitPattern: -5)

    /// Nil for a start offset the converter cannot be aligned to.
    init?(kind: Kind, start: UInt32, next: LZCoder) {
        let (unfilteredMax, alignment) = kind.lookahead
        if start & (alignment - 1) != 0 { return nil }
        self.kind = kind
        self.next = next
        nowPos = start
        allocated = 2 * unfilteredMax
        buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: allocated)
        buffer.initialize(repeating: 0, count: allocated)
    }

    deinit {
        buffer.deallocate()
    }

    private func copyOrCode(
        _ inp: LZIn, _ inPos: inout Int, _ inSize: Int,
        _ out: UnsafeMutablePointer<UInt8>, _ outPos: inout Int, _ outSize: Int
    ) -> LZRet {
        let ret = next.code(inp, &inPos, inSize, out, &outPos, outSize)
        if ret == .streamEnd {
            endWasReached = true
            return .ok
        }
        return ret
    }

    private func callFilter(_ p: UnsafeMutablePointer<UInt8>, _ count: Int) -> Int {
        let done: Int
        switch kind {
        case .x86: done = x86(p, count)
        case .powerpc: done = BCJ.powerpc(p, count, nowPos)
        case .ia64: done = BCJ.ia64(p, count, nowPos)
        case .arm: done = BCJ.arm(p, count, nowPos)
        case .armthumb: done = BCJ.armthumb(p, count, nowPos)
        case .sparc: done = BCJ.sparc(p, count, nowPos)
        case .arm64: done = BCJ.arm64(p, count, nowPos)
        }
        nowPos = nowPos &+ UInt32(truncatingIfNeeded: done)
        return done
    }

    /// Copy `buffer[pos..<filtered]` to the output.
    private func flush(_ out: UnsafeMutablePointer<UInt8>, _ outPos: inout Int, _ outSize: Int) {
        let n = Swift.min(filtered - pos, outSize - outPos)
        if n > 0 {
            (out + outPos).update(from: buffer + pos, count: n)
            pos += n
            outPos += n
        }
    }

    func code(
        _ inp: LZIn, _ inPos: inout Int, _ inSize: Int,
        _ out: UnsafeMutablePointer<UInt8>, _ outPos: inout Int, _ outSize: Int
    ) -> LZRet {
        // Converted bytes left from the previous call go out first.
        if pos < filtered {
            flush(out, &outPos, outSize)
            if pos < filtered { return .ok }
            if endWasReached { return .streamEnd }
        }
        filtered = 0

        // Convert in place in the output when it is large enough, else in the small buffer.
        let outAvail = outSize - outPos
        let bufAvail = size - pos
        if outAvail > bufAvail || bufAvail == 0 {
            let outStart = outPos
            if bufAvail > 0 {
                (out + outPos).update(from: buffer + pos, count: bufAvail)
            }
            outPos += bufAvail
            let ret = copyOrCode(inp, &inPos, inSize, out, &outPos, outSize)
            if ret != .ok { return ret }
            let count = outPos - outStart
            let done = count == 0 ? 0 : callFilter(out + outStart, count)
            let unfiltered = count - done
            pos = 0
            size = unfiltered
            if endWasReached {
                size = 0
            } else if unfiltered > 0 {
                // The tail may be half of a branch instruction; keep it for the next call.
                outPos -= unfiltered
                buffer.update(from: out + outPos, count: unfiltered)
            }
        } else if pos > 0 {
            buffer.update(from: buffer + pos, count: bufAvail)
            size -= pos
            pos = 0
        }

        if size > 0 {
            let ret = copyOrCode(inp, &inPos, inSize, buffer, &size, allocated)
            if ret != .ok { return ret }
            filtered = callFilter(buffer, size)
            if endWasReached { filtered = size }
            flush(out, &outPos, outSize)
        }
        if endWasReached && pos == size { return .streamEnd }
        return .ok
    }

    private func x86(_ buffer: UnsafeMutablePointer<UInt8>, _ size: Int) -> Int {
        let allowed: [Bool] = [true, true, true, false, true, false, false, false]
        let bitNumber: [UInt32] = [0, 1, 2, 2, 3, 3, 3, 3]
        var mask = prevMask
        var prev = prevPos
        if size < 5 { return 0 }
        if nowPos &- prev > 5 { prev = nowPos &- 5 }
        let limit = size - 5
        var i = 0
        while i <= limit {
            var b = buffer[i]
            if b != 0xE8 && b != 0xE9 {
                i += 1
                continue
            }
            let here = nowPos &+ UInt32(truncatingIfNeeded: i)
            let offset = here &- prev
            prev = here
            if offset > 5 {
                mask = 0
            } else {
                for _ in 0..<offset {
                    mask &= 0x77
                    mask <<= 1
                }
            }
            b = buffer[i + 4]
            if (b == 0 || b == 0xFF) && allowed[Int((mask >> 1) & 0x7)] && (mask >> 1) < 0x10 {
                var src = UInt32(b) << 24 | UInt32(buffer[i + 3]) << 16 | UInt32(buffer[i + 2]) << 8 | UInt32(buffer[i + 1])
                var dest: UInt32
                while true {
                    dest = src &- (here &+ 5)
                    if mask == 0 { break }
                    let n = bitNumber[Int(mask >> 1)]
                    b = UInt8(truncatingIfNeeded: dest >> (24 - n * 8))
                    if !(b == 0 || b == 0xFF) { break }
                    src = dest ^ ((UInt32(1) << (32 - n * 8)) &- 1)
                }
                buffer[i + 4] = UInt8(truncatingIfNeeded: ~(((dest >> 24) & 1) &- 1))
                buffer[i + 3] = UInt8(truncatingIfNeeded: dest >> 16)
                buffer[i + 2] = UInt8(truncatingIfNeeded: dest >> 8)
                buffer[i + 1] = UInt8(truncatingIfNeeded: dest)
                i += 5
                mask = 0
            } else {
                i += 1
                mask |= 1
                if b == 0 || b == 0xFF { mask |= 0x10 }
            }
        }
        prevMask = mask
        prevPos = prev
        return i
    }

    private static func powerpc(_ buffer: UnsafeMutablePointer<UInt8>, _ size: Int, _ nowPos: UInt32) -> Int {
        var i = 0
        while i + 4 <= size {
            if buffer[i] >> 2 == 0x12 && buffer[i + 3] & 3 == 1 {
                let src = (UInt32(buffer[i]) & 3) << 24 | UInt32(buffer[i + 1]) << 16 | UInt32(buffer[i + 2]) << 8
                    | (UInt32(buffer[i + 3]) & ~UInt32(3))
                let dest = src &- (nowPos &+ UInt32(truncatingIfNeeded: i))
                buffer[i] = 0x48 | UInt8(truncatingIfNeeded: (dest >> 24) & 0x03)
                buffer[i + 1] = UInt8(truncatingIfNeeded: dest >> 16)
                buffer[i + 2] = UInt8(truncatingIfNeeded: dest >> 8)
                buffer[i + 3] &= 0x03
                buffer[i + 3] |= UInt8(truncatingIfNeeded: dest)
            }
            i += 4
        }
        return i
    }

    private static func ia64(_ buffer: UnsafeMutablePointer<UInt8>, _ size: Int, _ nowPos: UInt32) -> Int {
        let branchTable: [UInt32] = [
            0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0,
            4, 4, 6, 6, 0, 0, 7, 7,
            4, 4, 0, 0, 4, 4, 0, 0,
        ]
        var i = 0
        while i + 16 <= size {
            let mask = branchTable[Int(buffer[i] & 0x1F)]
            var bitPos = 5
            for slot in 0..<3 {
                defer { bitPos += 41 }
                if (mask >> UInt32(slot)) & 1 == 0 { continue }
                let bytePos = bitPos >> 3
                let bitRes = UInt64(bitPos & 7)
                var instruction: UInt64 = 0
                for j in 0..<6 {
                    instruction += UInt64(buffer[i + j + bytePos]) << UInt64(8 * j)
                }
                var norm = instruction >> bitRes
                if (norm >> 37) & 0xF == 0x5 && (norm >> 9) & 0x7 == 0 {
                    var src = UInt32(truncatingIfNeeded: (norm >> 13) & 0xFFFFF)
                    src |= UInt32(truncatingIfNeeded: (norm >> 36) & 1) << 20
                    src <<= 4
                    var dest = src &- (nowPos &+ UInt32(truncatingIfNeeded: i))
                    dest >>= 4
                    norm &= ~(UInt64(0x8FFFFF) << 13)
                    norm |= UInt64(dest & 0xFFFFF) << 13
                    norm |= UInt64(dest & 0x100000) << (36 - 20)
                    instruction &= (UInt64(1) << bitRes) - 1
                    instruction |= norm << bitRes
                    for j in 0..<6 {
                        buffer[i + j + bytePos] = UInt8(truncatingIfNeeded: instruction >> UInt64(8 * j))
                    }
                }
            }
            i += 16
        }
        return i
    }

    private static func arm(_ buffer: UnsafeMutablePointer<UInt8>, _ size: Int, _ nowPos: UInt32) -> Int {
        var i = 0
        while i + 4 <= size {
            if buffer[i + 3] == 0xEB {
                var src = UInt32(buffer[i + 2]) << 16 | UInt32(buffer[i + 1]) << 8 | UInt32(buffer[i])
                src <<= 2
                var dest = src &- (nowPos &+ UInt32(truncatingIfNeeded: i) &+ 8)
                dest >>= 2
                buffer[i + 2] = UInt8(truncatingIfNeeded: dest >> 16)
                buffer[i + 1] = UInt8(truncatingIfNeeded: dest >> 8)
                buffer[i] = UInt8(truncatingIfNeeded: dest)
            }
            i += 4
        }
        return i
    }

    private static func armthumb(_ buffer: UnsafeMutablePointer<UInt8>, _ size: Int, _ nowPos: UInt32) -> Int {
        var i = 0
        while i + 4 <= size {
            if buffer[i + 1] & 0xF8 == 0xF0 && buffer[i + 3] & 0xF8 == 0xF8 {
                var src = (UInt32(buffer[i + 1]) & 7) << 19 | UInt32(buffer[i]) << 11
                    | (UInt32(buffer[i + 3]) & 7) << 8 | UInt32(buffer[i + 2])
                src <<= 1
                var dest = src &- (nowPos &+ UInt32(truncatingIfNeeded: i) &+ 4)
                dest >>= 1
                buffer[i + 1] = 0xF0 | UInt8(truncatingIfNeeded: (dest >> 19) & 0x7)
                buffer[i] = UInt8(truncatingIfNeeded: dest >> 11)
                buffer[i + 3] = 0xF8 | UInt8(truncatingIfNeeded: (dest >> 8) & 0x7)
                buffer[i + 2] = UInt8(truncatingIfNeeded: dest)
                i += 2
            }
            i += 2
        }
        return i
    }

    private static func sparc(_ buffer: UnsafeMutablePointer<UInt8>, _ size: Int, _ nowPos: UInt32) -> Int {
        var i = 0
        while i + 4 <= size {
            if (buffer[i] == 0x40 && buffer[i + 1] & 0xC0 == 0x00) || (buffer[i] == 0x7F && buffer[i + 1] & 0xC0 == 0xC0) {
                var src = UInt32(buffer[i]) << 24 | UInt32(buffer[i + 1]) << 16 | UInt32(buffer[i + 2]) << 8
                    | UInt32(buffer[i + 3])
                src <<= 2
                var dest = src &- (nowPos &+ UInt32(truncatingIfNeeded: i))
                dest >>= 2
                dest = (((0 &- ((dest >> 22) & 1)) << 22) & 0x3FFF_FFFF) | (dest & 0x3FFFFF) | 0x4000_0000
                buffer[i] = UInt8(truncatingIfNeeded: dest >> 24)
                buffer[i + 1] = UInt8(truncatingIfNeeded: dest >> 16)
                buffer[i + 2] = UInt8(truncatingIfNeeded: dest >> 8)
                buffer[i + 3] = UInt8(truncatingIfNeeded: dest)
            }
            i += 4
        }
        return i
    }

    private static func arm64(_ buffer: UnsafeMutablePointer<UInt8>, _ size: Int, _ nowPos: UInt32) -> Int {
        var i = 0
        while i + 4 <= size {
            defer { i += 4 }
            var pc = nowPos &+ UInt32(truncatingIfNeeded: i)
            var instr = UInt32(buffer[i]) | UInt32(buffer[i + 1]) << 8 | UInt32(buffer[i + 2]) << 16
                | UInt32(buffer[i + 3]) << 24
            if instr >> 26 == 0x25 {
                let src = instr
                instr = 0x9400_0000
                pc >>= 2
                pc = 0 &- pc
                instr |= (src &+ pc) & 0x03FF_FFFF
            } else if instr & 0x9F00_0000 == 0x9000_0000 {
                let src = ((instr >> 29) & 3) | ((instr >> 3) & 0x001F_FFFC)
                if (src &+ 0x0002_0000) & 0x001C_0000 != 0 { continue }
                instr &= 0x9000_001F
                pc >>= 12
                pc = 0 &- pc
                let dest = src &+ pc
                instr |= (dest & 3) << 29
                instr |= (dest & 0x0003_FFFC) << 3
                instr |= (0 &- (dest & 0x0002_0000)) & 0x00E0_0000
            } else {
                continue
            }
            buffer[i] = UInt8(truncatingIfNeeded: instr)
            buffer[i + 1] = UInt8(truncatingIfNeeded: instr >> 8)
            buffer[i + 2] = UInt8(truncatingIfNeeded: instr >> 16)
            buffer[i + 3] = UInt8(truncatingIfNeeded: instr >> 24)
        }
        return i
    }
}

// MARK: - LZ layer

/// `lzma_dict`: the sliding window, a circular buffer of `size` bytes.
///
/// liblzma allocates the whole window up front. Here it grows with the output, so a header
/// that claims a 4 GiB dictionary costs nothing until that much data has been produced.
private final class LZDict {
    let size: Int
    private(set) var buf: UnsafeMutablePointer<UInt8>
    /// Allocated bytes; equal to `size` once the window has been filled.
    private(set) var cap: Int
    var pos = 0
    var full = 0
    var limit = 0
    var needReset = false

    init(dictSize: UInt32) {
        size = (Swift.max(Int(dictSize), 4096) + 15) & ~15
        cap = Swift.min(size, 1 << 16)
        buf = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
        if cap == size { buf[size - 1] = 0 }
    }

    deinit {
        buf.deallocate()
    }

    /// Make `buf[..<limit]` writable.
    func reserve(_ limit: Int) {
        if limit <= cap { return }
        let grown = Swift.min(size, Swift.max(limit, cap * 2))
        let fresh = UnsafeMutablePointer<UInt8>.allocate(capacity: grown)
        // Nothing has wrapped yet, so the valid bytes are `buf[..<full]`.
        fresh.update(from: buf, count: full)
        buf.deallocate()
        buf = fresh
        cap = grown
        if cap == size { buf[size - 1] = 0 }
    }

    /// `lz_decoder_reset`.
    func reset() {
        pos = 0
        full = 0
        if cap == size { buf[size - 1] = 0 }
        needReset = false
    }
}

/// `lz_decoder.c` with the LZMA1 or LZMA2 decoder behind it. This is always the last link
/// of a chain, so it reads the compressed input directly.
private final class LZDecoder: LZCoder {
    private enum Seq { case control, uncompressed1, uncompressed2, compressed0, compressed1, properties, lzma, copy }

    private let dict: LZDict
    private let lzma = LZMA1Core()
    private let isLZMA2: Bool

    // `lzma2_decoder.c` state.
    private var sequence = Seq.control
    private var nextSequence = Seq.control
    private var uncompressedSize = 0
    private var compressedSize = 0
    private var needProperties = true
    private var needDictionaryReset = true
    private var lc = 0
    private var lp = 0
    private var pb = 0

    init(lzma2DictSize: UInt32) {
        dict = LZDict(dictSize: lzma2DictSize)
        isLZMA2 = true
    }

    /// A bare LZMA1 stream. `uncompressedSize` may be `LZMA1Core.unknownSize`.
    init(lzma1 lc: Int, _ lp: Int, _ pb: Int, dictSize: UInt32, uncompressedSize: UInt64, allowEOPM: Bool) {
        dict = LZDict(dictSize: dictSize)
        isLZMA2 = false
        lzma.reset(lc: lc, lp: lp, pb: pb)
        lzma.setUncompressed(uncompressedSize, allowEOPM: allowEOPM || uncompressedSize == LZMA1Core.unknownSize)
    }

    /// `decode_buffer`: run the decoder against the window and copy what it wrote.
    func code(
        _ inp: LZIn, _ inPos: inout Int, _ inSize: Int,
        _ out: UnsafeMutablePointer<UInt8>, _ outPos: inout Int, _ outSize: Int
    ) -> LZRet {
        while true {
            if dict.pos == dict.size { dict.pos = 0 }
            let dictStart = dict.pos
            dict.limit = dict.pos + Swift.min(outSize - outPos, dict.size - dict.pos)
            dict.reserve(dict.limit)
            let ret = isLZMA2 ? lzma2(inp, &inPos, inSize) : lzma.code(dict, inp, &inPos, inSize)
            let count = dict.pos - dictStart
            if count > 0 {
                (out + outPos).update(from: dict.buf + dictStart, count: count)
            }
            outPos += count
            if dict.needReset {
                dict.reset()
                if ret != .ok || outPos == outSize { return ret }
            } else if ret != .ok || outPos == outSize || dict.pos < dict.size {
                return ret
            }
        }
    }

    /// `lzma2_decode`.
    private func lzma2(_ inp: LZIn, _ inPos: inout Int, _ inSize: Int) -> LZRet {
        while inPos < inSize || sequence == .lzma {
            switch sequence {
            case .control:
                let control = Int(inp.base[inPos])
                inPos += 1
                if control == 0x00 { return .streamEnd }
                if control >= 0xE0 || control == 1 {
                    needProperties = true
                    needDictionaryReset = true
                } else if needDictionaryReset {
                    return .error
                }
                if control >= 0x80 {
                    uncompressedSize = (control & 0x1F) << 16
                    sequence = .uncompressed1
                    if control >= 0xC0 {
                        needProperties = false
                        nextSequence = .properties
                    } else if needProperties {
                        return .error
                    } else {
                        nextSequence = .lzma
                        if control >= 0xA0 { lzma.reset(lc: lc, lp: lp, pb: pb) }
                    }
                } else {
                    if control > 2 { return .error }
                    sequence = .compressed0
                    nextSequence = .copy
                }
                if needDictionaryReset {
                    needDictionaryReset = false
                    dict.needReset = true
                    return .ok
                }
            case .uncompressed1:
                uncompressedSize += Int(inp.base[inPos]) << 8
                inPos += 1
                sequence = .uncompressed2
            case .uncompressed2:
                uncompressedSize += Int(inp.base[inPos]) + 1
                inPos += 1
                sequence = .compressed0
                lzma.setUncompressed(UInt64(uncompressedSize), allowEOPM: false)
            case .compressed0:
                compressedSize = Int(inp.base[inPos]) << 8
                inPos += 1
                sequence = .compressed1
            case .compressed1:
                compressedSize += Int(inp.base[inPos]) + 1
                inPos += 1
                sequence = nextSequence
            case .properties:
                let byte = inp.base[inPos]
                inPos += 1
                guard let (c, l, p) = decodeLclppb(byte) else { return .error }
                (lc, lp, pb) = (c, l, p)
                lzma.reset(lc: lc, lp: lp, pb: pb)
                sequence = .lzma
            case .lzma:
                let inStart = inPos
                let ret = lzma.code(dict, inp, &inPos, inSize)
                // The range decoder is not held to the chunk; reading past it is an error.
                let used = inPos - inStart
                if used > compressedSize { return .error }
                compressedSize -= used
                if ret != .streamEnd { return ret }
                if compressedSize != 0 { return .error }
                sequence = .control
            case .copy:
                // `dict_write`: a chunk stored without compression.
                let count = Swift.min(Swift.min(inSize - inPos, compressedSize), dict.limit - dict.pos)
                if count > 0 {
                    (dict.buf + dict.pos).update(from: inp.base + inPos, count: count)
                    inPos += count
                    dict.pos += count
                    compressedSize -= count
                    if dict.pos > dict.full { dict.full = dict.pos }
                }
                if compressedSize != 0 { return .ok }
                sequence = .control
            }
        }
        return .ok
    }
}

/// `lzma_decoder.c`: the LZMA1 symbol decoder.
///
/// liblzma can stop in the middle of a symbol when the input runs out and resume there
/// later. This decoder reads a symbol in one piece instead: near the end of the input it
/// decodes the symbol on trial, and when the symbol turns out to need bytes that have not
/// arrived it undoes the trial and reports all input as taken, which is what the caller of
/// liblzma sees.
private final class LZMA1Core {
    static let unknownSize = UInt64.max

    private enum Pending { case none, literal, shortRep, copy }
    /// Where a symbol was when the input ran out: before its first bit, inside it, or at
    /// the last byte of an end marker.
    private enum Stall { case none, start, middle, endMarker }

    // Offsets into `probs`.
    private static let isMatch = 0
    private static let isRep = 192
    private static let isRep0 = 204
    private static let isRep1 = 216
    private static let isRep2 = 228
    private static let isRep0Long = 240
    private static let distSlot = 432
    private static let posSpecial = 688
    private static let posAlign = 802
    private static let matchLen = 818
    private static let repLen = 1332
    private static let literal = 1846
    private static let probCount = 1846 + 0x300 * 16

    private static let top: UInt32 = 1 << 24
    /// More input bytes than one symbol can take.
    private static let margin = 40
    private static let nextLiteralState: [Int] = [0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 4, 5]

    private let probs = UnsafeMutablePointer<UInt16>.allocate(capacity: LZMA1Core.probCount)
    /// Probabilities changed by the symbol being tried, so the trial can be undone.
    private let journalIndex = UnsafeMutablePointer<Int32>.allocate(capacity: 64)
    private let journalValue = UnsafeMutablePointer<UInt16>.allocate(capacity: 64)
    /// Zero-padded copy of the last input bytes, for a trial that starts near the end.
    private let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 2 * LZMA1Core.margin)

    private var range: UInt32 = 0xFFFF_FFFF
    private var code: UInt32 = 0
    private var initBytesLeft = 5
    /// Input offset of the range decoder. Behind the reported position after a stall.
    private var rcPos = 0
    private var state = 0
    private var rep0: UInt32 = 0
    private var rep1: UInt32 = 0
    private var rep2: UInt32 = 0
    private var rep3: UInt32 = 0
    private var posMask = 0
    private var lc = 0
    private var lpMask = 0
    private var uncompressedSize = LZMA1Core.unknownSize
    private var allowEOPM = true

    private var pending = Pending.none
    private var pendingByte: UInt8 = 0
    private var pendingLen = 0
    private var stall = Stall.none
    private var stallSize = 0

    init() {
        probs.initialize(repeating: 1024, count: LZMA1Core.probCount)
        journalIndex.initialize(repeating: 0, count: 64)
        journalValue.initialize(repeating: 0, count: 64)
        scratch.initialize(repeating: 0, count: 2 * LZMA1Core.margin)
    }

    deinit {
        probs.deallocate()
        journalIndex.deallocate()
        journalValue.deallocate()
        scratch.deallocate()
    }

    /// `lzma_decoder_reset`.
    func reset(lc: Int, lp: Int, pb: Int) {
        posMask = (1 << pb) - 1
        self.lc = lc
        lpMask = (1 << lp) - 1
        probs.update(repeating: 1024, count: LZMA1Core.literal + (0x300 << (lc + lp)))
        state = 0
        rep0 = 0
        rep1 = 0
        rep2 = 0
        rep3 = 0
        range = 0xFFFF_FFFF
        code = 0
        initBytesLeft = 5
        pending = .none
        stall = .none
    }

    /// `lzma_decoder_uncompressed`.
    func setUncompressed(_ size: UInt64, allowEOPM: Bool) {
        uncompressedSize = size
        self.allowEOPM = allowEOPM
    }

    /// `lzma_decode`: decode into `dict.buf[dict.pos..<dict.limit]`.
    func code(_ dict: LZDict, _ inp: LZIn, _ inPos: inout Int, _ inSize: Int) -> LZRet {
        // The range decoder starts with five bytes, the first of them zero.
        while initBytesLeft > 0 {
            if inPos == inSize { return .ok }
            let byte = inp.base[inPos]
            if initBytesLeft == 5 && byte != 0 { return .error }
            code = (code << 8) | UInt32(byte)
            inPos += 1
            initBytesLeft -= 1
        }

        var resumed = stall
        if resumed == .none {
            rcPos = inPos
        } else if inSize == stallSize {
            return .ok
        }
        stall = .none

        let buf = dict.buf
        let size = dict.size
        let wrapped = dict.cap == size
        var pos = dict.pos
        var full = dict.full
        var limit = dict.limit
        let dictStart = pos

        // liblzma decides per call whether an end marker may follow the known size.
        var eopmValid = uncompressedSize == LZMA1Core.unknownSize
        var mightFinish = false
        if uncompressedSize != LZMA1Core.unknownSize && uncompressedSize <= UInt64(limit - pos) {
            limit = pos + Int(uncompressedSize)
            mightFinish = true
        }

        var ret = LZRet.ok
        var range = self.range
        var code = self.code
        var rcPos = self.rcPos
        var state = self.state
        var rep0 = self.rep0
        var rep1 = self.rep1
        var rep2 = self.rep2
        var rep3 = self.rep3
        let probs = self.probs
        let journalIndex = self.journalIndex
        let journalValue = self.journalValue
        let posMask = self.posMask
        let lc = self.lc
        let lpMask = self.lpMask
        var src = inp.base
        var journalCount = 0
        var journalStep = 0

        @inline(__always) func bit(_ index: Int) -> UInt32 {
            if range < LZMA1Core.top {
                range <<= 8
                code = (code << 8) | UInt32(src[rcPos])
                rcPos &+= 1
            }
            let p = UInt32(probs[index])
            journalIndex[journalCount] = Int32(truncatingIfNeeded: index)
            journalValue[journalCount] = UInt16(truncatingIfNeeded: p)
            journalCount &+= journalStep
            let bound = (range >> 11) &* p
            if code < bound {
                range = bound
                probs[index] = UInt16(truncatingIfNeeded: p &+ ((2048 &- p) >> 5))
                return 0
            }
            range &-= bound
            code &-= bound
            probs[index] = UInt16(truncatingIfNeeded: p &- (p >> 5))
            return 1
        }

        @inline(__always) func direct() -> UInt32 {
            if range < LZMA1Core.top {
                range <<= 8
                code = (code << 8) | UInt32(src[rcPos])
                rcPos &+= 1
            }
            range >>= 1
            code &-= range
            let t = 0 &- (code >> 31)
            code &+= range & t
            return t &+ 1
        }

        @inline(__always) func length(_ base: Int, _ posState: Int) -> Int {
            var symbol: UInt32 = 1
            if bit(base) == 0 {
                let low = base + 2 + posState * 8
                symbol = (symbol << 1) | bit(low + Int(symbol))
                symbol = (symbol << 1) | bit(low + Int(symbol))
                symbol = (symbol << 1) | bit(low + Int(symbol))
                return Int(symbol) - 8 + 2
            }
            if bit(base + 1) == 0 {
                let mid = base + 130 + posState * 8
                symbol = (symbol << 1) | bit(mid + Int(symbol))
                symbol = (symbol << 1) | bit(mid + Int(symbol))
                symbol = (symbol << 1) | bit(mid + Int(symbol))
                return Int(symbol) - 8 + 2 + 8
            }
            let high = base + 258
            repeat {
                symbol = (symbol << 1) | bit(high + Int(symbol))
            } while symbol < 256
            return Int(symbol) - 256 + 2 + 16
        }

        /// `dict_get`.
        @inline(__always) func get(_ distance: UInt32) -> UInt8 {
            let d = Int(distance)
            if d < pos { return buf[pos - d - 1] }
            return wrapped ? buf[pos - d - 1 + size] : 0
        }

        /// `dict_repeat`: copy up to `len` bytes from `rep0 + 1` back; the rest is returned.
        @inline(__always) func copyMatch(_ len: Int) -> Int {
            let left = Swift.min(limit - pos, len)
            let back = Int(rep0) + 1
            if back <= pos {
                if back >= left {
                    (buf + pos).update(from: buf + pos - back, count: left)
                    pos += left
                } else {
                    var from = pos - back
                    let end = pos + left
                    while pos < end {
                        buf[pos] = buf[from]
                        pos += 1
                        from += 1
                    }
                }
            } else {
                var from = pos - back + size
                let end = pos + left
                while pos < end {
                    buf[pos] = buf[from]
                    pos += 1
                    from += 1
                    if from == size { from = 0 }
                }
            }
            if full < pos { full = pos }
            return len - left
        }

        // Finish the write the previous call had no room for.
        var blocked = false
        switch pending {
        case .none:
            break
        case .literal, .shortRep:
            if pos == limit {
                blocked = true
            } else {
                buf[pos] = pending == .literal ? pendingByte : get(rep0)
                pos += 1
                if full < pos { full = pos }
                pending = .none
            }
        case .copy:
            pendingLen = copyMatch(pendingLen)
            if pendingLen != 0 {
                blocked = true
            } else {
                pending = .none
            }
        }

        var savedRange: UInt32 = 0
        var savedCode: UInt32 = 0
        var savedPos = 0
        var savedState = 0
        var saved0: UInt32 = 0
        var saved1: UInt32 = 0
        var saved2: UInt32 = 0
        var saved3: UInt32 = 0

        /// Undo the symbol on trial.
        @inline(__always) func undo(_ kind: Stall) {
            range = savedRange
            code = savedCode
            rcPos = savedPos
            state = savedState
            rep0 = saved0
            rep1 = saved1
            rep2 = saved2
            rep3 = saved3
            var i = journalCount
            while i > 0 {
                i -= 1
                probs[Int(journalIndex[i])] = journalValue[i]
            }
            stall = kind
        }

        symbols: while !blocked {
            if mightFinish && pos == limit {
                // All bytes are out. The stream ends here unless an end marker follows.
                if range < LZMA1Core.top {
                    if rcPos == inSize {
                        stall = .start
                        break
                    }
                    range <<= 8
                    code = (code << 8) | UInt32(inp.base[rcPos])
                    rcPos += 1
                }
                if code == 0 {
                    ret = .streamEnd
                    break
                }
                if !allowEOPM {
                    ret = .error
                    break
                }
                // liblzma forgets this permission when it resumes inside a symbol.
                if resumed != .middle { eopmValid = true }
            }
            if resumed == .endMarker { eopmValid = true }
            resumed = .none

            let trial = rcPos &+ LZMA1Core.margin > inSize
            if trial {
                if range < LZMA1Core.top && rcPos == inSize {
                    stall = .start
                    break
                }
                savedRange = range
                savedCode = code
                savedPos = rcPos
                savedState = state
                saved0 = rep0
                saved1 = rep1
                saved2 = rep2
                saved3 = rep3
                journalCount = 0
                journalStep = 1
                if rcPos + LZMA1Core.margin > inp.count {
                    let have = inp.count - rcPos
                    scratch.update(repeating: 0, count: 2 * LZMA1Core.margin)
                    if have > 0 { scratch.update(from: inp.base + rcPos, count: have) }
                    src = UnsafePointer(scratch) - rcPos
                } else {
                    src = inp.base
                }
            } else {
                journalCount = 0
                journalStep = 0
                src = inp.base
            }

            let posState = pos & posMask
            if bit(LZMA1Core.isMatch + state * 16 + posState) == 0 {
                let context = ((pos & lpMask) << lc) + (Int(get(0)) >> (8 - lc))
                let coder = LZMA1Core.literal + 0x300 * context
                var symbol: UInt32 = 1
                if state < 7 {
                    repeat {
                        symbol = (symbol << 1) | bit(coder + Int(symbol))
                    } while symbol < 0x100
                } else {
                    // After a match the byte at the match distance predicts the literal.
                    var match = UInt32(get(rep0)) << 1
                    var offset: UInt32 = 0x100
                    repeat {
                        let matchBit = match & offset
                        let b = bit(coder + Int(offset + matchBit + symbol))
                        symbol = (symbol << 1) | b
                        offset &= b == 0 ? ~matchBit : matchBit
                        match <<= 1
                    } while symbol < 0x100
                }
                if trial && rcPos > inSize {
                    undo(.middle)
                    break
                }
                state = LZMA1Core.nextLiteralState[state]
                if pos == limit {
                    pending = .literal
                    pendingByte = UInt8(truncatingIfNeeded: symbol)
                    break
                }
                buf[pos] = UInt8(truncatingIfNeeded: symbol)
                pos += 1
                if full < pos { full = pos }
                continue
            }

            var len: Int
            if bit(LZMA1Core.isRep + state) == 0 {
                state = state < 7 ? 7 : 10
                rep3 = rep2
                rep2 = rep1
                rep1 = rep0
                len = length(LZMA1Core.matchLen, posState)
                let slots = LZMA1Core.distSlot + (Swift.min(len, 5) - 2) * 64
                var symbol: UInt32 = 1
                symbol = (symbol << 1) | bit(slots + Int(symbol))
                symbol = (symbol << 1) | bit(slots + Int(symbol))
                symbol = (symbol << 1) | bit(slots + Int(symbol))
                symbol = (symbol << 1) | bit(slots + Int(symbol))
                symbol = (symbol << 1) | bit(slots + Int(symbol))
                symbol = (symbol << 1) | bit(slots + Int(symbol))
                symbol -= 64
                if symbol < 4 {
                    rep0 = symbol
                } else {
                    var count = (symbol >> 1) - 1
                    rep0 = 2 + (symbol & 1)
                    if symbol < 14 {
                        rep0 <<= count
                        let base = LZMA1Core.posSpecial + Int(rep0) - Int(symbol) - 1
                        var node: UInt32 = 1
                        var shift: UInt32 = 0
                        repeat {
                            let b = bit(base + Int(node))
                            node = (node << 1) | b
                            rep0 &+= b << shift
                            shift += 1
                        } while shift < count
                    } else {
                        count -= 4
                        repeat {
                            rep0 = (rep0 << 1) &+ direct()
                            count -= 1
                        } while count > 0
                        rep0 <<= 4
                        var node: UInt32 = 1
                        var shift: UInt32 = 0
                        repeat {
                            let b = bit(LZMA1Core.posAlign + Int(node))
                            node = (node << 1) | b
                            rep0 &+= b << shift
                            shift += 1
                        } while shift < 4
                        if rep0 == UInt32.max {
                            // End marker.
                            if trial && rcPos > inSize {
                                undo(.middle)
                                break
                            }
                            if !eopmValid {
                                ret = .error
                                break
                            }
                            if range < LZMA1Core.top {
                                if rcPos == inSize {
                                    undo(.endMarker)
                                    break
                                }
                                range <<= 8
                                code = (code << 8) | UInt32(src[rcPos])
                                rcPos += 1
                            }
                            ret = code == 0 ? .streamEnd : .error
                            break
                        }
                    }
                }
                if trial && rcPos > inSize {
                    undo(.middle)
                    break
                }
                if full <= Int(rep0) {
                    ret = .error
                    break
                }
            } else {
                if full == 0 {
                    if trial && rcPos > inSize {
                        undo(.middle)
                    } else {
                        ret = .error
                    }
                    break
                }
                if bit(LZMA1Core.isRep0 + state) == 0 {
                    if bit(LZMA1Core.isRep0Long + state * 16 + posState) == 0 {
                        if trial && rcPos > inSize {
                            undo(.middle)
                            break
                        }
                        state = state < 7 ? 9 : 11
                        if pos == limit {
                            pending = .shortRep
                            break
                        }
                        buf[pos] = get(rep0)
                        pos += 1
                        if full < pos { full = pos }
                        continue
                    }
                } else if bit(LZMA1Core.isRep1 + state) == 0 {
                    let distance = rep1
                    rep1 = rep0
                    rep0 = distance
                } else if bit(LZMA1Core.isRep2 + state) == 0 {
                    let distance = rep2
                    rep2 = rep1
                    rep1 = rep0
                    rep0 = distance
                } else {
                    let distance = rep3
                    rep3 = rep2
                    rep2 = rep1
                    rep1 = rep0
                    rep0 = distance
                }
                state = state < 7 ? 8 : 11
                len = length(LZMA1Core.repLen, posState)
                if trial && rcPos > inSize {
                    undo(.middle)
                    break
                }
            }

            // A source that wraps needs the whole window to exist.
            if Int(rep0) >= pos && !wrapped {
                ret = .error
                break
            }
            len = copyMatch(len)
            if len != 0 {
                pending = .copy
                pendingLen = len
                break
            }
        }

        dict.pos = pos
        dict.full = full
        self.range = range
        self.code = code
        self.rcPos = rcPos
        self.state = state
        self.rep0 = rep0
        self.rep1 = rep1
        self.rep2 = rep2
        self.rep3 = rep3
        if stall != .none {
            // liblzma has taken every byte it was given into the unfinished symbol.
            stallSize = inSize
            inPos = inSize
        } else {
            inPos = rcPos
        }

        if uncompressedSize != LZMA1Core.unknownSize {
            uncompressedSize -= UInt64(pos - dictStart)
            // A symbol that still has bytes to write after the promised size.
            if uncompressedSize == 0 && ret == .ok && pending != .none { ret = .error }
        }
        if ret == .streamEnd {
            self.range = 0xFFFF_FFFF
            self.code = 0
            initBytesLeft = 5
            pending = .none
        }
        return ret
    }
}
