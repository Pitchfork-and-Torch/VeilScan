// Stream filters and PNG row predictors. Port of the decode half of `veilscan.hunt.pdf`.

enum PDFFilters {
    /// `_filter_names`: a single name, or the names of an array.
    static func names(_ dict: PDFDict) -> [[UInt8]] {
        switch dict[PDFKey.filter] {
        case .name(let name)?:
            return [name]
        case .array(let items)?:
            return items.compactMap { $0.nameValue }
        default:
            return []
        }
    }

    /// `_decode_stream`: nil for an unknown filter or a payload that does not decode.
    /// DCT and JPX payloads pass through unchanged.
    static func decode(_ dict: PDFDict, _ raw: [UInt8]) -> [UInt8]? {
        var data = raw
        for name in names(dict) {
            if name == PDFName.flateDecode {
                guard let out = inflate(data) else { return nil }
                data = out
            } else if name == PDFName.asciiHexDecode {
                guard let out = asciiHex(data) else { return nil }
                data = out
            } else if name == PDFName.ascii85Decode {
                guard let out = ascii85(data) else { return nil }
                data = out
            } else if name == PDFName.dctDecode || name == PDFName.jpxDecode {
                continue
            } else {
                return nil
            }
        }
        return data
    }

    /// `_inflate`: zlib framing first, raw DEFLATE second, each under the hunt budget.
    static func inflate(_ data: [UInt8]) -> [UInt8]? {
        if let out = boundedInflate(data, format: .zlib, what: "PDF Flate stream") { return out }
        return boundedInflate(data, format: .raw, what: "PDF Flate stream")
    }

    /// Hex digits of the payload, every other byte dropped. An odd digit count fails.
    static func asciiHex(_ data: [UInt8]) -> [UInt8]? {
        var out: [UInt8] = []
        out.reserveCapacity(data.count / 2)
        var high: UInt8 = 0
        var half = false
        for c in data {
            guard let v = PDFChar.hexValue(c) else { continue }
            if half {
                out.append(high << 4 | v)
                half = false
            } else {
                high = v
                half = true
            }
        }
        return half ? nil : out
    }

    /// Python `base64.a85decode(data, adobe=True)`.
    ///
    /// The payload must end with `~>`. White space is space, tab, LF, CR, and VT only, `z`
    /// is four zero bytes between groups, and a group above 2^32 - 1 fails.
    static func ascii85(_ data: [UInt8]) -> [UInt8]? {
        let n = data.count
        if n < 2 || data[n - 2] != 0x7E || data[n - 1] != 0x3E { return nil }
        var from = 0
        if data[0] == 0x3C && data[1] == 0x7E { from = 2 }
        let to = n - 2
        var out: [UInt8] = []
        if to > from { out.reserveCapacity((to - from) / 5 * 4 + 4) }
        var acc: UInt64 = 0
        var held = 0
        // Python pads the input with four `u`, decodes, then drops the bytes the padding made.
        var i = from
        let end = max(from, to) + 4
        while i < end {
            let x: UInt8 = i < to ? data[i] : 0x75
            i += 1
            if x >= 0x21 && x <= 0x75 {
                acc = acc * 85 + UInt64(x - 33)
                held += 1
                if held == 5 {
                    if acc > 0xFFFF_FFFF { return nil }
                    out.append(UInt8(acc >> 24))
                    out.append(UInt8((acc >> 16) & 0xFF))
                    out.append(UInt8((acc >> 8) & 0xFF))
                    out.append(UInt8(acc & 0xFF))
                    acc = 0
                    held = 0
                }
            } else if x == 0x7A {
                if held != 0 { return nil }
                out.append(contentsOf: [0, 0, 0, 0])
            } else if x == 0x20 || x == 0x09 || x == 0x0A || x == 0x0D || x == 0x0B {
                continue
            } else {
                return nil
            }
        }
        let padding = 4 - held
        if padding > 0 {
            out.removeLast(min(padding, out.count))
        }
        return out
    }

    /// `_stream_predictor`: (predictor, columns) of /DecodeParms or /DP.
    static func streamPredictor(_ dict: PDFDict) -> (predictor: PDFInt, columns: PDFInt?) {
        var params = dict.firstTruthy(PDFKey.decodeParms, PDFKey.dp)
        if case .array(let items)? = params, let head = items.first { params = head }
        guard case .dict(let p)? = params else { return (PDFInt(1), nil) }
        var predictor = PDFInt(1)
        if let value = p[PDFKey.predictor]?.asInt, !value.isZero { predictor = value }
        return (predictor, p[PDFKey.columns]?.asInt)
    }

    /// `_maybe_unfilter`: undo a PNG predictor on an object stream.
    static func maybeUnfilter(_ dict: PDFDict, _ data: [UInt8]) -> [UInt8]? {
        let (predictor, columns) = streamPredictor(dict)
        if predictor.compare(1) <= 0 { return data }
        if predictor.compare(10) < 0 || predictor.compare(15) > 0 { return nil }
        guard let columns, !columns.isZero else { return nil }
        return unfilterRows(data, columns)
    }

    /// `_unpredict`: undo the predictor of an image stream.
    static func unpredict(_ dict: PDFDict, _ data: [UInt8], columns: Int) -> [UInt8]? {
        var params = dict.firstTruthy(PDFKey.decodeParms, PDFKey.dp)
        if case .array(let items)? = params, let head = items.first { params = head }
        var predictor = PDFInt(1)
        if case .dict(let p)? = params, let value = p[PDFKey.predictor]?.asInt { predictor = value }
        if predictor.compare(1) <= 0 { return data }
        if predictor.compare(10) >= 0 { return unfilterRows(data, PDFInt(columns)) }
        return nil
    }

    /// `_unfilter_rows`: PNG row filters with one byte per sample, as the reference applies
    /// them. Nil when the rows do not divide the data or a filter type is unknown.
    static func unfilterRows(_ data: [UInt8], _ columns: PDFInt) -> [UInt8]? {
        if columns.compare(0) <= 0 { return nil }
        // A row wider than any buffer divides only an empty stream, which has no rows.
        guard let width = columns.intValue, width < Int.max / 2 else { return data.isEmpty ? [] : nil }
        let stride = width + 1
        if data.count % stride != 0 { return nil }
        let rows = data.count / stride
        if rows == 0 { return [] }
        var out = [UInt8](repeating: 0, count: rows * width)
        for r in 0..<rows {
            let filter = data[r * stride]
            let src = r * stride + 1
            let dst = r * width
            let up = dst - width
            switch filter {
            case 0:
                for i in 0..<width { out[dst + i] = data[src + i] }
            case 1:
                var left: UInt8 = 0
                for i in 0..<width {
                    left = data[src + i] &+ left
                    out[dst + i] = left
                }
            case 2:
                if r == 0 {
                    for i in 0..<width { out[dst + i] = data[src + i] }
                } else {
                    for i in 0..<width { out[dst + i] = data[src + i] &+ out[up + i] }
                }
            case 3:
                var left = 0
                for i in 0..<width {
                    let above = r == 0 ? 0 : Int(out[up + i])
                    let value = data[src + i] &+ UInt8((left + above) / 2)
                    out[dst + i] = value
                    left = Int(value)
                }
            case 4:
                var left = 0
                var upperLeft = 0
                for i in 0..<width {
                    let above = r == 0 ? 0 : Int(out[up + i])
                    let value = data[src + i] &+ UInt8(paeth(left, above, upperLeft))
                    out[dst + i] = value
                    left = Int(value)
                    upperLeft = above
                }
            default:
                return nil
            }
        }
        return out
    }

    private static func paeth(_ a: Int, _ b: Int, _ c: Int) -> Int {
        let p = a + b - c
        let pa = abs(p - a)
        let pb = abs(p - b)
        let pc = abs(p - c)
        if pa <= pb && pa <= pc { return a }
        if pb <= pc { return b }
        return c
    }
}

extension PDFInt {
    /// Sign of `self - k`.
    func compare(_ k: Int) -> Int {
        if let v = intValue { return v < k ? -1 : (v > k ? 1 : 0) }
        return isNegative ? -1 : 1
    }
}
