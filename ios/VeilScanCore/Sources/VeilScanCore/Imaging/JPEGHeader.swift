/// What Pillow learns about a JPEG before it decodes anything.
///
/// Port of the marker walk in Pillow's `JpegImagePlugin._open`. The walk decides the
/// mode and size, and it is stricter in places than the decoder that runs after it, so
/// a file can fail here that libjpeg alone would read.
struct JPEGOpenInfo {
    var mode: String
    var width: Int
    var height: Int
    /// False when the walk ran off the file before a start of scan marker.
    var hasScan: Bool

    static let notIdentified = "cannot identify image file"

    static func read(_ data: [UInt8]) throws -> JPEGOpenInfo {
        try data.withUnsafeBufferPointer { try read($0) }
    }

    private static func read(_ d: UnsafeBufferPointer<UInt8>) throws -> JPEGOpenInfo {
        let n = d.count
        guard n >= 3, d[0] == 0xFF, d[1] == 0xD8, d[2] == 0xFF else {
            throw ImageDecodeError(notIdentified)
        }
        var pos = 3
        var mode = ""
        var width = 0
        var height = 0
        var hasScan = false
        var iccSegments: [[UInt8]] = []

        // Body of a length-prefixed segment, with Pillow's two failure modes.
        func segment() throws -> (start: Int, count: Int) {
            guard pos + 2 <= n else {
                pos = n
                throw ImageDecodeError(notIdentified)
            }
            let length = (Int(d[pos]) << 8 | Int(d[pos + 1])) - 2
            pos += 2
            if length <= 0 { return (pos, 0) }
            guard pos + length <= n else { throw ImageDecodeError("Truncated File Read") }
            let start = pos
            pos += length
            return (start, length)
        }

        // `current` is the byte Pillow holds in `s`, or -1 once the file is exhausted.
        var current = 0xFF
        while current >= 0 {
            if current != 0xFF {
                // Junk between segments is skipped one byte at a time.
                current = pos < n ? Int(d[pos]) : -1
                pos += 1
                continue
            }
            guard pos < n else { break }
            let code = Int(d[pos])
            pos += 1

            switch code {
            case 0xC0...0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF, 0xDE:
                let (start, count) = try segment()
                guard count >= 5 else { throw ImageDecodeError(notIdentified) }
                width = Int(d[start + 3]) << 8 | Int(d[start + 4])
                height = Int(d[start + 1]) << 8 | Int(d[start + 2])
                guard d[start] == 8, count >= 6 else { throw ImageDecodeError(notIdentified) }
                switch d[start + 5] {
                case 1: mode = "L"
                case 3: mode = "RGB"
                case 4: mode = "CMYK"
                default: throw ImageDecodeError(notIdentified)
                }
                if !iccSegments.isEmpty {
                    let first = iccSegments.min { $0.lexicographicallyPrecedes($1) }!
                    guard first.count >= 14 else { throw ImageDecodeError(notIdentified) }
                    iccSegments = []
                }
                guard (count - 6) % 3 == 0 else { throw ImageDecodeError(notIdentified) }
            case 0xC4, 0xCC, 0xDA, 0xDC, 0xDD, 0xDF, 0xFE:
                _ = try segment()
            case 0xE0...0xEF:
                let (start, count) = try segment()
                try application(code, UnsafeBufferPointer(rebasing: d[start..<start + count]), &iccSegments)
            case 0xDB:
                let (start, count) = try segment()
                var at = start
                let end = start + count
                while at < end {
                    let size = d[at] >> 4 == 0 ? 65 : 129
                    guard end - at >= size else { throw ImageDecodeError(notIdentified) }
                    at += size
                }
            case 0xC8, 0xD0...0xD9, 0xF0...0xFD:
                break
            case 0xFF:
                // Padding before a marker.
                continue
            case 0x00:
                current = pos < n ? Int(d[pos]) : -1
                pos += 1
                continue
            default:
                throw ImageDecodeError(notIdentified)
            }

            if code == 0xDA {
                hasScan = true
                break
            }
            current = pos < n ? Int(d[pos]) : -1
            pos += 1
        }

        guard !mode.isEmpty, width > 0, height > 0 else { throw ImageDecodeError(notIdentified) }
        return JPEGOpenInfo(mode: mode, width: width, height: height, hasScan: hasScan)
    }

    /// The application segments Pillow parses far enough to fail on.
    private static func application(
        _ code: Int, _ s: UnsafeBufferPointer<UInt8>, _ iccSegments: inout [[UInt8]]
    ) throws {
        func starts(_ prefix: [UInt8]) -> Bool {
            guard s.count >= prefix.count else { return false }
            for i in 0..<prefix.count where s[i] != prefix[i] { return false }
            return true
        }
        if code == 0xE0, starts(Array("JFIF".utf8)) {
            guard s.count >= 7 else { throw ImageDecodeError(notIdentified) }
        } else if code == 0xE1, starts(Array("Exif".utf8) + [0, 0]) {
            return
        } else if code == 0xE1, starts(Array("http://ns.adobe.com/xap/1.0/".utf8) + [0]) {
            return
        } else if code == 0xE2, starts(Array("FPXR".utf8) + [0]) {
            return
        } else if code == 0xE2, starts(Array("ICC_PROFILE".utf8) + [0]) {
            iccSegments.append(Array(s))
        } else if code == 0xED, starts(Array("Photoshop 3.0".utf8) + [0]) {
            // Image resource blocks. A block that ends right after its id has no name
            // length byte, which Pillow does not guard against.
            var offset = 14
            let marker = Array("8BIM".utf8)
            while offset + 4 <= s.count, s[offset] == marker[0], s[offset + 1] == marker[1],
                s[offset + 2] == marker[2], s[offset + 3] == marker[3]
            {
                offset += 4
                guard offset + 2 <= s.count else { return }
                offset += 2
                guard offset < s.count else { throw ImageDecodeError(notIdentified) }
                offset += 1 + Int(s[offset])
                offset += offset & 1
                guard offset + 4 <= s.count else { return }
                let size =
                    Int(s[offset]) << 24 | Int(s[offset + 1]) << 16 | Int(s[offset + 2]) << 8 | Int(s[offset + 3])
                offset += 4
                offset += size
                offset += offset & 1
            }
        } else if code == 0xEE, starts(Array("Adobe".utf8)) {
            guard s.count >= 7 else { throw ImageDecodeError(notIdentified) }
        }
    }
}
