// Embedded files and image XObjects. Port of the payload half of `veilscan.hunt.pdf`.

/// Objects grouped by number, in order of first appearance. Each group is sorted by file
/// offset, so its last entry is the current revision.
struct PDFObjectIndex {
    private(set) var order: [PDFInt] = []
    private(set) var groups: [PDFInt: [Int]] = [:]

    init(_ objects: [PDFObject]) {
        for (at, object) in objects.enumerated() {
            if groups[object.num] == nil {
                order.append(object.num)
                groups[object.num] = [at]
            } else {
                groups[object.num]?.append(at)
            }
        }
        for num in order {
            guard let group = groups[num], group.count > 1 else { continue }
            let sorted = PDFDocument.stableOrder(group.map { objects[$0].offset }).map { group[$0] }
            groups[num] = sorted
        }
    }

    /// `_latest`: index of the current revision of object `num`.
    func latest(_ num: PDFInt) -> Int? {
        groups[num]?.last
    }
}

enum PDFImages {
    /// `_embedded_payloads`: (name, decoded bytes, object offset) of every embedded file
    /// stream, named by the file specification that points at it.
    static func embeddedPayloads(_ document: PDFDocument, _ objects: [PDFObject]) -> [(String, [UInt8], Int)] {
        var names: [PDFInt: String] = [:]
        for object in objects {
            guard case .dict(let dict) = object.value, case .dict(let ef)? = dict[PDFKey.ef] else { continue }
            var fileName = "obj-\(object.num)"
            if case .string(let raw)? = dict.firstTruthy(PDFKey.uf, PDFKey.f) {
                let label = PDFText.decode(raw).pyStrip()
                if !label.isEmpty { fileName = label }
            }
            if case .ref(let num, _)? = ef.firstTruthy(PDFKey.uf, PDFKey.f) {
                names[num] = fileName
            }
        }
        var out: [(String, [UInt8], Int)] = []
        var seen = Set<PDFInt>()
        for object in objects {
            guard let raw = document.rawStream(object), case .dict(let dict) = object.value else { continue }
            let typed = dict[PDFKey.type]?.isName(PDFName.embeddedFile) ?? false
            if !(typed || names[object.num] != nil) || seen.contains(object.num) { continue }
            seen.insert(object.num)
            guard let payload = PDFFilters.decode(dict, raw) else { continue }
            out.append((names[object.num] ?? "obj-\(object.num)", payload, object.offset))
        }
        return out
    }

    /// `_resolve_value`: follow references, at most four deep. A dangling one stays a reference.
    static func resolveValue(_ value: PDFValue?, _ index: PDFObjectIndex, _ objects: [PDFObject]) -> PDFValue? {
        var current = value
        var depth = 0
        while case .ref(let num, _)? = current, depth < 4 {
            guard let at = index.latest(num) else { return current }
            current = objects[at].value
            depth += 1
        }
        return current
    }

    /// `_ncomp`: samples per pixel of a device or calibrated gray or RGB color space.
    static func componentCount(_ colorSpace: PDFValue?) -> Int? {
        switch colorSpace {
        case .name(let name)?:
            if name == PDFName.deviceGray { return 1 }
            if name == PDFName.deviceRGB { return 3 }
            return nil
        case .array(let items)?:
            guard case .name(let head)? = items.first else { return nil }
            if head == PDFName.deviceRGB || head == PDFName.calRGB { return 3 }
            if head == PDFName.deviceGray || head == PDFName.calGray { return 1 }
            return nil
        default:
            return nil
        }
    }

    /// `_image_png`: an 8-bit gray or RGB image XObject as PNG bytes, or nil when the filter,
    /// predictor, color space, or size is not one the reference walks.
    ///
    /// The reference encodes with Pillow. The PNG here holds the same pixels, size, and mode;
    /// its compressed bytes differ.
    static func imagePNG(
        _ dict: PDFDict, _ decoded: [UInt8], _ index: PDFObjectIndex, _ objects: [PDFObject]
    ) -> [UInt8]? {
        guard let w = dict[PDFKey.width]?.asInt?.intValue, let h = dict[PDFKey.height]?.asInt?.intValue else {
            return nil
        }
        // `_as_int(...) or 8`
        var bits = PDFInt(8)
        if let value = dict[PDFKey.bitsPerComponent]?.asInt, !value.isZero { bits = value }
        if w <= 0 || h <= 0 || w > 8000 || h > 8000 || bits.intValue != 8 { return nil }
        if w * h > 1_500_000 { return nil }
        guard let components = componentCount(resolveValue(dict[PDFKey.colorSpace], index, objects)) else {
            return nil
        }
        let size = w * h * components
        guard let raw = PDFFilters.unpredict(dict, decoded, columns: w * components), raw.count >= size else {
            return nil
        }
        let pixels = raw.count == size ? raw : Array(raw[0..<size])
        return PNGWriter.encode(width: w, height: h, channels: components, pixels: pixels)
    }

    /// `_recurse_kind`: payloads the pipeline hunts as children.
    static func recurseKind(_ blob: [UInt8]) -> Bool {
        if blob.count < 24 { return false }
        if blob.starts(withBytes: pdfHeader) { return blob.find(eof) >= 0 }
        if blob.starts(withBytes: PNG.signature) { return true }
        if blob[0] == 0xFF && blob[1] == 0xD8 { return true }
        if blob.starts(withBytes: gif87) || blob.starts(withBytes: gif89) { return true }
        if blob[0] == 0x42 && blob[1] == 0x4D { return true }
        if blob.starts(withBytes: riff) && (blob.hasBytes(wave, at: 8) || blob.hasBytes(webp, at: 8)) { return true }
        if blob.starts(withBytes: tiffLE) || blob.starts(withBytes: tiffBE) || blob.starts(withBytes: bigTiffLE) {
            return true
        }
        return false
    }

    private static let pdfHeader = Array("%PDF-".utf8)
    private static let eof = Array("%%EOF".utf8)
    private static let gif87 = Array("GIF87a".utf8)
    private static let gif89 = Array("GIF89a".utf8)
    private static let riff = Array("RIFF".utf8)
    private static let wave = Array("WAVE".utf8)
    private static let webp = Array("WEBP".utf8)
    private static let tiffLE: [UInt8] = [0x49, 0x49, 0x2A, 0x00]
    private static let tiffBE: [UInt8] = [0x4D, 0x4D, 0x00, 0x2A]
    private static let bigTiffLE: [UInt8] = [0x49, 0x49, 0x2B, 0x00]
}
