/// gzip decoder with the call semantics of Python `zlib.decompressobj(zlib.MAX_WBITS | 16)`.
///
/// The hunt reads one gzip member with a single bounded `decompress` call. zlib checks the
/// CRC-32 as soon as its four bytes are in, even when the ISIZE field that follows is still
/// missing, and a `max_length` of 0 means unbounded. Both rules are kept here.
public enum Gzip {
    /// Python `zlib.decompressobj(31).decompress(data, max_length=limit)`.
    ///
    /// `limit` nil is unbounded, and so is 0, as in zlib. The output never grows past a
    /// positive `limit`. `consumed` is where `unused_data` starts once the member ends.
    public static func decode(_ data: [UInt8], limit: Int? = nil) -> CodecResult {
        let engine = GzipDecompressor(data)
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
}

/// Python `zlib.decompressobj(31)` over a fixed buffer. One gzip member; bytes after it
/// stay unused.
final class GzipDecompressor: StreamDecompressor {
    private let data: [UInt8]
    private let start: Int
    private(set) var eof = false
    private(set) var needsInput = true
    private(set) var position: Int

    private enum Phase { case header, body, crc, size, done }
    private var phase = Phase.header
    private var header: [UInt8] = []
    private var headerPos: Int
    private var flags: UInt8 = 0
    private var extraLeft = -1
    private var inflater: InflateStream?
    private var crc: UInt32 = 0
    private var sizeMod: UInt32 = 0
    private var produced = 0
    private var trailer: [UInt8] = []
    private var broken = false

    init(_ data: [UInt8], start: Int = 0) {
        self.data = data
        let s = Swift.min(Swift.max(0, start), data.count)
        self.start = s
        self.headerPos = s
        self.position = s
    }

    func decompress(upTo watermark: Int, maxLength: Int?) throws -> [UInt8] {
        if broken { throw CodecError.corrupt }
        if eof { throw CodecError.endOfStream }
        let fed = Swift.min(Swift.max(watermark, headerPos), data.count)
        // zlib treats max_length 0 as unbounded.
        var room = maxLength ?? -1
        if room == 0 { room = -1 }

        if phase == .header {
            try parseHeader(fed)
            if phase == .header {
                needsInput = true
                position = headerPos
                return []
            }
        }

        var out: [UInt8] = []
        let roomLimit = room
        if phase == .body {
            guard let inflater else { throw CodecError.corrupt }
            // The trailer is read only after the deflate stream ends, so the inflater may
            // see the rest of the fed input.
            let piece = try inflater.decompress(upTo: fed, maxLength: room < 0 ? nil : room)
            if !piece.isEmpty {
                crc = CRC32.checksum(piece, seed: crc)
                produced += piece.count
                sizeMod = sizeMod &+ UInt32(truncatingIfNeeded: piece.count)
                out = piece
            }
            position = inflater.position
            if inflater.eof {
                phase = .crc
                headerPos = inflater.position
            } else {
                // A max_length stop leaves input unconsumed; otherwise zlib wants more input.
                let stopped = room >= 0 && piece.count >= room && !inflater.eof
                needsInput = !stopped
                return out
            }
        }

        if phase == .crc || phase == .size {
            try finishTrailer(fed)
        }
        // A positive max_length that filled up stops the call even when the trailer is short.
        if !eof && roomLimit > 0 && produced >= roomLimit {
            needsInput = false
        }
        return out
    }

    private func parseHeader(_ fed: Int) throws {
        while phase == .header {
            if header.isEmpty {
                // zlib checks the magic after two bytes, and the method and flags after four.
                if fed - headerPos < 2 {
                    position = headerPos
                    return
                }
                if data[headerPos] != 0x1F || data[headerPos + 1] != 0x8B {
                    broken = true
                    throw CodecError.corrupt
                }
                if fed - headerPos < 4 {
                    position = headerPos
                    return
                }
                if data[headerPos + 2] != 8 || data[headerPos + 3] & 0xE0 != 0 {
                    broken = true
                    throw CodecError.corrupt
                }
                if fed - headerPos < 10 {
                    position = headerPos
                    return
                }
                let h = Array(data[headerPos..<(headerPos + 10)])
                flags = h[3]
                header = h
                headerPos += 10
                extraLeft = flags & 4 != 0 ? -1 : 0
                if flags & 4 == 0 && flags & 8 == 0 && flags & 16 == 0 && flags & 2 == 0 {
                    beginBody()
                    return
                }
                continue
            }
            if flags & 4 != 0 && extraLeft < 0 {
                if fed - headerPos < 2 {
                    position = headerPos
                    return
                }
                extraLeft = Int(data[headerPos]) | Int(data[headerPos + 1]) << 8
                header.append(data[headerPos])
                header.append(data[headerPos + 1])
                headerPos += 2
            }
            if extraLeft > 0 {
                let take = Swift.min(extraLeft, fed - headerPos)
                if take > 0 {
                    header.append(contentsOf: data[headerPos..<(headerPos + take)])
                    headerPos += take
                    extraLeft -= take
                }
                if extraLeft > 0 {
                    position = headerPos
                    return
                }
            }
            if flags & 8 != 0 {
                guard skipString(fed) else { position = headerPos; return }
            }
            if flags & 16 != 0 {
                guard skipString(fed) else { position = headerPos; return }
            }
            if flags & 2 != 0 {
                if fed - headerPos < 2 {
                    position = headerPos
                    return
                }
                let want = Int(data[headerPos]) | Int(data[headerPos + 1]) << 8
                headerPos += 2
                if want != Int(CRC32.checksum(header) & 0xFFFF) {
                    broken = true
                    throw CodecError.corrupt
                }
            }
            beginBody()
        }
    }

    /// Reads a zero-terminated field into `header`. False when the fed input ends first.
    private func skipString(_ fed: Int) -> Bool {
        while headerPos < fed {
            let b = data[headerPos]
            header.append(b)
            headerPos += 1
            if b == 0 { return true }
        }
        return false
    }

    private func beginBody() {
        inflater = InflateStream(data, start: headerPos)
        phase = .body
        position = headerPos
    }

    private func finishTrailer(_ fed: Int) throws {
        while headerPos < fed && (phase == .crc || phase == .size) {
            trailer.append(data[headerPos])
            headerPos += 1
            position = headerPos
            if phase == .crc && trailer.count == 4 {
                let want = UInt32(trailer[0]) | UInt32(trailer[1]) << 8 | UInt32(trailer[2]) << 16 | UInt32(trailer[3]) << 24
                if want != crc {
                    broken = true
                    throw CodecError.corrupt
                }
                trailer.removeAll(keepingCapacity: true)
                phase = .size
            } else if phase == .size && trailer.count == 4 {
                let want = UInt32(trailer[0]) | UInt32(trailer[1]) << 8 | UInt32(trailer[2]) << 16 | UInt32(trailer[3]) << 24
                if want != sizeMod {
                    broken = true
                    throw CodecError.corrupt
                }
                phase = .done
                eof = true
                needsInput = false
                position = headerPos
                return
            }
        }
        needsInput = true
        position = headerPos
    }
}
