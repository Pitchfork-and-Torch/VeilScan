/// Huffman bit reading for the JPEG reader.
///
/// libjpeg-turbo keeps up to 64 bits in a register and refills it by two different
/// rules (a checked byte loop, and an unchecked six byte fetch when plenty of input is
/// buffered). Which rule ran decides how far past the last coded bit the reader has
/// looked, and that decides whether a file cut off without an end marker still decodes.
/// Both rules are kept here as they are in `jdhuff.c`.

/// Input position and bit register. Lives behind a pointer so the hot loops read and
/// write it without going through a class.
struct JPEGBitState {
    var base: UnsafePointer<UInt8>
    /// End of the input the reader may look at right now.
    var limit = 0
    /// Next byte to read, as of the last completed step.
    var pos = 0
    var buffer: UInt64 = 0
    var bitsLeft = 0
    /// A marker found inside entropy-coded data, or 0.
    var unreadMarker = 0
    /// Set once a scan has run into a marker early; what is left decodes as zeros.
    var insufficientData = false
}

/// A Huffman table prepared for decoding (`d_derived_tbl`).
final class JPEGHuffmanTable {
    /// `(length << 8) | symbol` for every 8-bit prefix, or length 9 when the code is longer.
    let lookup: UnsafeMutablePointer<Int32>
    let maxcode: UnsafeMutablePointer<Int32>
    let valoffset: UnsafeMutablePointer<Int32>
    let huffval: UnsafeMutablePointer<UInt8>

    /// Returns nil where libjpeg rejects the table.
    init?(bits: [UInt8], values: [UInt8], isDC: Bool) {
        lookup = .allocate(capacity: 256)
        maxcode = .allocate(capacity: 18)
        valoffset = .allocate(capacity: 18)
        huffval = .allocate(capacity: 256)
        for i in 0..<256 { huffval[i] = i < values.count ? values[i] : 0 }

        var huffsize = [Int](repeating: 0, count: 257)
        var huffcode = [Int](repeating: 0, count: 257)
        var p = 0
        for l in 1...16 {
            let count = Int(bits[l])
            if p + count > 256 { return nil }
            for _ in 0..<count {
                huffsize[p] = l
                p += 1
            }
        }
        huffsize[p] = 0
        let symbols = p

        var code = 0
        var si = huffsize[0]
        p = 0
        while huffsize[p] != 0 {
            while huffsize[p] == si {
                huffcode[p] = code
                p += 1
                code += 1
            }
            if code >= 1 << si { return nil }
            code <<= 1
            si += 1
        }

        p = 0
        for l in 1...16 {
            if bits[l] != 0 {
                valoffset[l] = Int32(p - huffcode[p])
                p += Int(bits[l])
                maxcode[l] = Int32(huffcode[p - 1])
            } else {
                valoffset[l] = 0
                maxcode[l] = -1
            }
        }
        valoffset[0] = 0
        maxcode[0] = -1
        valoffset[17] = 0
        maxcode[17] = 0xFFFFF

        for i in 0..<256 { lookup[i] = 9 << 8 }
        p = 0
        for l in 1...8 {
            for _ in 0..<Int(bits[l]) {
                var lookbits = huffcode[p] << (8 - l)
                for _ in 0..<(1 << (8 - l)) {
                    lookup[lookbits] = Int32(l << 8) | Int32(huffval[p])
                    lookbits += 1
                }
                p += 1
            }
        }

        if isDC {
            for i in 0..<symbols where huffval[i] > 15 { return nil }
        }
    }

    deinit {
        lookup.deallocate()
        maxcode.deallocate()
        valoffset.deallocate()
        huffval.deallocate()
    }

    var pointers: JPEGHuffmanPointers {
        JPEGHuffmanPointers(lookup: lookup, maxcode: maxcode, valoffset: valoffset, huffval: huffval)
    }
}

/// Borrowed view of a `JPEGHuffmanTable` for inner loops.
struct JPEGHuffmanPointers {
    var lookup: UnsafePointer<Int32>
    var maxcode: UnsafePointer<Int32>
    var valoffset: UnsafePointer<Int32>
    var huffval: UnsafePointer<UInt8>
}

/// One block of the current MCU.
struct JPEGMCUBlock {
    var dc: JPEGHuffmanPointers
    var ac: JPEGHuffmanPointers
    /// Index into the scan's component list, for the DC predictor.
    var scanIndex: Int
    var dcNeeded: Bool
    var acNeeded: Bool
}

@inline(__always)
func jpegExtend(_ x: Int, _ s: Int) -> Int {
    x < (1 << (s - 1)) ? x - (1 << s) + 1 : x
}

/// The checked reader (`jpeg_fill_bit_buffer` and the `HUFF_DECODE` macro).
struct JPEGBitReader {
    var buffer: UInt64
    var bits: Int
    var pos: Int
    let state: UnsafeMutablePointer<JPEGBitState>

    init(_ state: UnsafeMutablePointer<JPEGBitState>) {
        self.state = state
        buffer = state.pointee.buffer
        bits = state.pointee.bitsLeft
        pos = state.pointee.pos
    }

    @inline(__always)
    func commit() {
        state.pointee.buffer = buffer
        state.pointee.bitsLeft = bits
        state.pointee.pos = pos
    }

    /// Load the register up to at least 57 bits. False means the input ran out before
    /// that, even when `count` bits were already there: libjpeg suspends the same way.
    @inline(never)
    mutating func fill(_ count: Int) -> Bool {
        if state.pointee.unreadMarker == 0 {
            let base = state.pointee.base
            let limit = state.pointee.limit
            var p = pos
            var buf = buffer
            var n = bits
            while n < 57 {
                if p >= limit { return false }
                var c = base[p]
                p += 1
                if c == 0xFF {
                    repeat {
                        if p >= limit { return false }
                        c = base[p]
                        p += 1
                    } while c == 0xFF
                    if c == 0 {
                        c = 0xFF
                    } else {
                        state.pointee.unreadMarker = Int(c)
                        pos = p
                        buffer = buf
                        bits = n
                        padWithZeros(count)
                        return true
                    }
                }
                buf = (buf << 8) | UInt64(c)
                n += 8
            }
            pos = p
            buffer = buf
            bits = n
            return true
        }
        padWithZeros(count)
        return true
    }

    @inline(__always)
    private mutating func padWithZeros(_ count: Int) {
        if count > bits {
            state.pointee.insufficientData = true
            buffer <<= UInt64(57 - bits)
            bits = 57
        }
    }

    @inline(__always)
    mutating func need(_ count: Int) -> Bool {
        bits < count ? fill(count) : true
    }

    @inline(__always)
    mutating func get(_ count: Int) -> Int {
        bits -= count
        return Int(truncatingIfNeeded: buffer >> UInt64(bits)) & ((1 << count) - 1)
    }

    /// Next Huffman symbol, or -1 when the input ran out.
    @inline(__always)
    mutating func decode(_ table: JPEGHuffmanPointers) -> Int {
        if bits < 8 {
            if !fill(0) { return -1 }
            if bits < 8 { return decodeLong(table, 1) }
        }
        let entry = Int(table.lookup[Int(truncatingIfNeeded: buffer >> UInt64(bits - 8)) & 0xFF])
        let length = entry >> 8
        if length <= 8 {
            bits -= length
            return entry & 0xFF
        }
        return decodeLong(table, length)
    }

    @inline(never)
    mutating func decodeLong(_ table: JPEGHuffmanPointers, _ minBits: Int) -> Int {
        var length = minBits
        if !need(length) { return -1 }
        var code = get(length)
        while code > Int(table.maxcode[length]) {
            code <<= 1
            if !need(1) { return -1 }
            code |= get(1)
            length += 1
        }
        if length > 16 { return 0 }
        return Int(table.huffval[(code + Int(table.valoffset[length])) & 0xFF])
    }
}

/// The unchecked reader (`decode_mcu_fast`). The caller guarantees at least 512 bytes
/// of input per block past the starting position.
struct JPEGFastBitReader {
    var buffer: UInt64
    var bits: Int
    var p: UnsafePointer<UInt8>
    var sawMarker = false

    @inline(__always)
    mutating func fill() {
        if bits <= 16 {
            let word = UInt64(bigEndian: UnsafeRawPointer(p).loadUnaligned(as: UInt64.self))
            // A zero byte in `inverted` is an 0xFF among the six bytes about to be taken.
            let inverted = ~word | 0xFFFF
            if (inverted &- 0x0101_0101_0101_0101) & ~inverted & 0x8080_8080_8080_8080 == 0 {
                buffer = (buffer << 48) | (word >> 16)
                p += 6
            } else {
                for _ in 0..<6 { byte() }
            }
            bits += 48
        }
    }

    @inline(__always)
    private mutating func byte() {
        let c0 = p[0]
        let c1 = p[1]
        p += 1
        buffer = (buffer << 8) | UInt64(c0)
        if c0 == 0xFF {
            p += 1
            if c1 != 0 {
                // A marker ends the data. Stay on it and feed zero bits from here on.
                sawMarker = true
                p -= 2
                buffer &= ~0xFF
            }
        }
    }

    @inline(__always)
    mutating func get(_ count: Int) -> Int {
        bits -= count
        return Int(truncatingIfNeeded: buffer >> UInt64(bits)) & ((1 << count) - 1)
    }

    @inline(__always)
    mutating func decode(_ table: JPEGHuffmanPointers) -> Int {
        fill()
        var s = Int(table.lookup[Int(truncatingIfNeeded: buffer >> UInt64(bits - 8)) & 0xFF])
        var length = s >> 8
        bits -= length
        s &= 0xFF
        if length > 8 {
            s = Int(truncatingIfNeeded: buffer >> UInt64(bits)) & ((1 << length) - 1)
            while s > Int(table.maxcode[length]) {
                s <<= 1
                bits -= 1
                s |= Int(truncatingIfNeeded: buffer >> UInt64(bits)) & 1
                length += 1
            }
            s = length > 16 ? 0 : Int(table.huffval[(s + Int(table.valoffset[length])) & 0xFF])
        }
        return s
    }
}

enum JPEGSequential {
    /// `decode_mcu_slow`. False means the input ran out; nothing was committed.
    static func decodeChecked(
        _ state: UnsafeMutablePointer<JPEGBitState>, _ blocks: UnsafePointer<JPEGMCUBlock>, _ count: Int,
        _ lastDC: UnsafeMutablePointer<Int32>, _ output: UnsafePointer<UnsafeMutablePointer<Int16>>,
        _ natural: UnsafePointer<Int>
    ) -> Bool {
        var reader = JPEGBitReader(state)
        var dc = (lastDC[0], lastDC[1], lastDC[2], lastDC[3])
        for blkn in 0..<count {
            let info = blocks[blkn]
            let block = output[blkn]
            var s = reader.decode(info.dc)
            if s < 0 { return false }
            if s != 0 {
                if !reader.need(s) { return false }
                let r = reader.get(s)
                s = jpegExtend(r, s)
            }
            if info.dcNeeded {
                let value: Int32
                switch info.scanIndex {
                case 0:
                    dc.0 = dc.0 &+ Int32(truncatingIfNeeded: s)
                    value = dc.0
                case 1:
                    dc.1 = dc.1 &+ Int32(truncatingIfNeeded: s)
                    value = dc.1
                case 2:
                    dc.2 = dc.2 &+ Int32(truncatingIfNeeded: s)
                    value = dc.2
                default:
                    dc.3 = dc.3 &+ Int32(truncatingIfNeeded: s)
                    value = dc.3
                }
                block[0] = Int16(truncatingIfNeeded: value)
            }
            let ac = info.ac
            var k = 1
            if info.acNeeded {
                while k < 64 {
                    s = reader.decode(ac)
                    if s < 0 { return false }
                    var r = s >> 4
                    s &= 15
                    if s != 0 {
                        k += r
                        if !reader.need(s) { return false }
                        r = reader.get(s)
                        block[natural[k]] = Int16(truncatingIfNeeded: jpegExtend(r, s))
                    } else {
                        if r != 15 { break }
                        k += 15
                    }
                    k += 1
                }
            } else {
                while k < 64 {
                    s = reader.decode(ac)
                    if s < 0 { return false }
                    let r = s >> 4
                    s &= 15
                    if s != 0 {
                        k += r
                        if !reader.need(s) { return false }
                        reader.bits -= s
                    } else {
                        if r != 15 { break }
                        k += 15
                    }
                    k += 1
                }
            }
        }
        reader.commit()
        lastDC[0] = dc.0
        lastDC[1] = dc.1
        lastDC[2] = dc.2
        lastDC[3] = dc.3
        return true
    }

    /// `decode_mcu_fast`. False means a marker turned up; nothing was committed and the
    /// checked reader has to take the MCU.
    static func decodeUnchecked(
        _ state: UnsafeMutablePointer<JPEGBitState>, _ blocks: UnsafePointer<JPEGMCUBlock>, _ count: Int,
        _ lastDC: UnsafeMutablePointer<Int32>, _ output: UnsafePointer<UnsafeMutablePointer<Int16>>,
        _ natural: UnsafePointer<Int>
    ) -> Bool {
        let base = state.pointee.base
        var reader = JPEGFastBitReader(
            buffer: state.pointee.buffer, bits: state.pointee.bitsLeft, p: base + state.pointee.pos)
        var dc = (lastDC[0], lastDC[1], lastDC[2], lastDC[3])
        for blkn in 0..<count {
            let info = blocks[blkn]
            let block = output[blkn]
            var s = reader.decode(info.dc)
            if s != 0 {
                reader.fill()
                let r = reader.get(s)
                s = jpegExtend(r, s)
            }
            if info.dcNeeded {
                let value: Int32
                switch info.scanIndex {
                case 0:
                    dc.0 = dc.0 &+ Int32(truncatingIfNeeded: s)
                    value = dc.0
                case 1:
                    dc.1 = dc.1 &+ Int32(truncatingIfNeeded: s)
                    value = dc.1
                case 2:
                    dc.2 = dc.2 &+ Int32(truncatingIfNeeded: s)
                    value = dc.2
                default:
                    dc.3 = dc.3 &+ Int32(truncatingIfNeeded: s)
                    value = dc.3
                }
                block[0] = Int16(truncatingIfNeeded: value)
            }
            let ac = info.ac
            var k = 1
            if info.acNeeded {
                while k < 64 {
                    s = reader.decode(ac)
                    var r = s >> 4
                    s &= 15
                    if s != 0 {
                        k += r
                        reader.fill()
                        r = reader.get(s)
                        block[natural[k]] = Int16(truncatingIfNeeded: jpegExtend(r, s))
                    } else {
                        if r != 15 { break }
                        k += 15
                    }
                    k += 1
                }
            } else {
                while k < 64 {
                    s = reader.decode(ac)
                    let r = s >> 4
                    s &= 15
                    if s != 0 {
                        k += r
                        reader.fill()
                        reader.bits -= s
                    } else {
                        if r != 15 { break }
                        k += 15
                    }
                    k += 1
                }
            }
        }
        if reader.sawMarker { return false }
        state.pointee.pos = reader.p - base
        state.pointee.buffer = reader.buffer
        state.pointee.bitsLeft = reader.bits
        lastDC[0] = dc.0
        lastDC[1] = dc.1
        lastDC[2] = dc.2
        lastDC[3] = dc.3
        return true
    }
}
