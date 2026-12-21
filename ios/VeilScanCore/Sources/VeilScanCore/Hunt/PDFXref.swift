// Object streams, xref streams, and trailers. Port of the PDF 1.5 half of `veilscan.hunt.pdf`.

extension PDFDocument {
    /// `_type_name(value.get("Type")) == name`
    static func hasType(_ value: PDFValue, _ name: [UInt8]) -> Bool {
        guard case .dict(let dict) = value, let type = dict[PDFKey.type] else { return false }
        return type.isName(name)
    }

    /// `_expand_objstms`: the objects plus the children of every object stream, under the
    /// object cap. Returns the notes and the number of object streams seen.
    func expandObjectStreams(_ objects: [PDFObject]) -> (objects: [PDFObject], notes: [String], count: Int) {
        var notes: [String] = []
        var extra: [PDFObject] = []
        var count = 0
        let cap = PDFDocument.maxObjects
        for object in objects {
            guard object.stream != nil, case .dict(let dict) = object.value else { continue }
            if !PDFDocument.hasType(object.value, PDFName.objStm) { continue }
            count += 1
            if objects.count + extra.count >= cap {
                notes.append("pdf object cap \(cap)")
                break
            }
            guard let raw = rawStream(object), let inflated = PDFFilters.decode(dict, raw) else { continue }
            guard let plain = PDFFilters.maybeUnfilter(dict, inflated) else { continue }
            let (kids, nested) = objectStreamChildren(plain, dict, containerOffset: object.offset)
            for num in nested {
                notes.append("nested object stream \(num) skipped")
            }
            let room = cap - objects.count - extra.count
            if room <= 0 {
                notes.append("pdf object cap \(cap)")
                break
            }
            if kids.count > room {
                extra.append(contentsOf: kids[0..<room])
                notes.append("pdf object cap \(cap)")
                break
            }
            extra.append(contentsOf: kids)
        }
        return (objects + extra, notes, count)
    }

    /// `_objstm_pairs`: `count` pairs of object number and offset from the stream header.
    private static func objectStreamPairs(_ syntax: PDFSyntax, _ count: Int) -> [(PDFInt, PDFInt)]? {
        var pairs: [(PDFInt, PDFInt)] = []
        var i = 0
        for _ in 0..<count {
            i = syntax.skip(i)
            guard let (num, afterNum) = try? syntax.parseNumber(i) else { return nil }
            i = syntax.skip(afterNum)
            guard let (offset, afterOffset) = try? syntax.parseNumber(i) else { return nil }
            i = afterOffset
            guard case .int(let n) = num, case .int(let o) = offset, !n.isNegative, !o.isNegative else { return nil }
            pairs.append((n, o))
        }
        return pairs
    }

    /// `_objstm_children`: the objects of one decoded object stream, and the numbers of
    /// nested object streams, which are not opened.
    private func objectStreamChildren(
        _ plain: [UInt8], _ dict: PDFDict, containerOffset: Int
    ) -> (kids: [PDFObject], nested: [PDFInt]) {
        guard let count = dict[PDFKey.n]?.asInt, let first = dict[PDFKey.first]?.asInt,
            !count.isNegative, !first.isNegative
        else { return ([], []) }
        let inner = PDFSyntax(plain)
        let wanted = min(count.intValue ?? PDFDocument.maxObjects, PDFDocument.maxObjects)
        guard let pairs = PDFDocument.objectStreamPairs(inner, wanted) else { return ([], []) }
        var kids: [PDFObject] = []
        var nested: [PDFInt] = []
        // pdf_pass -> _expand_objstms -> _objstm_children -> _parse_value
        let depth = passDepth + 3
        for (index, (num, relative)) in pairs.enumerated() {
            guard let base = first.intValue, let rel = relative.intValue else { continue }
            let (pos, overflow) = base.addingReportingOverflow(rel)
            if overflow || pos >= plain.count { continue }
            guard let (value, _) = try? inner.parseValue(pos, depth: depth) else { continue }
            if PDFDocument.hasType(value, PDFName.objStm) {
                nested.append(num)
                continue
            }
            kids.append(PDFObject(num: num, gen: PDFInt(0), offset: containerOffset + index, value: value, stream: nil))
        }
        return (kids, nested)
    }

    /// `_xref_entries`, reduced to what the pass reads: which object numbers an xref stream
    /// marks free. Nil when the stream cannot be read as an index.
    private func xrefFreeIndex(_ object: PDFObject) -> PDFXrefFree? {
        guard case .dict(let dict) = object.value, let raw = rawStream(object) else { return nil }
        guard case .array(let widthsRaw)? = dict[PDFKey.w], widthsRaw.count >= 3 else { return nil }
        var widths: [Int] = []
        for item in widthsRaw[0..<3] {
            guard let w = item.asInt?.intValue, w >= 0, w <= 8 else { return nil }
            widths.append(w)
        }
        let rowWidth = widths[0] + widths[1] + widths[2]
        if rowWidth <= 0 { return nil }
        let size = dict[PDFKey.size]?.asInt
        var index: [PDFValue]
        if case .array(let items)? = dict[PDFKey.index], items.count >= 2 {
            index = items
        } else {
            guard let size, !size.isNegative else { return nil }
            index = [.int(PDFInt(0)), .int(size)]
        }
        var ranges: [(start: PDFInt, count: PDFInt)] = []
        var i = 0
        while i < index.count - 1 {
            guard let start = index[i].asInt, let count = index[i + 1].asInt, !start.isNegative, !count.isNegative
            else { return nil }
            ranges.append((start, count))
            i += 2
        }
        guard var rows = PDFFilters.decode(dict, raw) else { return nil }
        let (predictor, columns) = PDFFilters.streamPredictor(dict)
        if predictor.compare(2) == 0 || predictor.compare(15) > 0 { return nil }
        if predictor.compare(10) >= 0 {
            // `columns or row_w`
            var width = PDFInt(rowWidth)
            if let columns, !columns.isZero { width = columns }
            guard let plain = PDFFilters.unfilterRows(rows, width) else { return nil }
            rows = plain
        }
        // A count that does not fit in the data fails before any row is read.
        var sections: [PDFXrefFree.Section] = []
        var total = 0
        for (start, count) in ranges {
            guard let c = count.intValue else { return nil }
            sections.append(PDFXrefFree.Section(start: start, count: c, firstRow: total))
            let (sum, overflow) = total.addingReportingOverflow(c)
            if overflow { return nil }
            total = sum
        }
        let (need, overflow) = total.multipliedReportingOverflow(by: rowWidth)
        if overflow || rows.count < need { return nil }
        return PDFXrefFree(rows: rows, sections: sections, typeWidth: widths[0], rowWidth: rowWidth)
    }

    /// `_trailer_pairs`: every `trailer << ... >>` outside a stream span.
    private func trailerPairs(_ spans: PDFSpanSet) -> [(Int, PDFDict)] {
        var out: [(Int, PDFDict)] = []
        let word = Array("trailer".utf8)
        var start = 0
        // pdf_pass -> _trailers_and_free -> _trailer_pairs -> _parse_dict
        let depth = passDepth + 3
        while true {
            let i = data.find(word, from: start)
            if i < 0 { break }
            start = i + 7
            if spans.contains(i) { continue }
            if i > 0 && !PDFChar.isWS(data[i - 1]) { continue }
            let j = syntax.skip(i + 7)
            if !syntax.starts("<<", at: j) { continue }
            guard let (dict, _) = try? syntax.parseDict(j, depth: depth) else { continue }
            out.append((i, dict))
        }
        return out
    }

    /// `_trailers_and_free`: trailer dictionaries and xref-stream dictionaries in file order,
    /// the object numbers the last readable xref stream frees, the xref stream count, notes.
    func trailersAndFree(
        _ spans: PDFSpanSet, _ objects: [PDFObject]
    ) -> (trailers: [PDFDict], free: PDFXrefFree, xrefCount: Int, notes: [String]) {
        var items: [(offset: Int, dict: PDFDict, object: Int?)] = []
        for (offset, dict) in trailerPairs(spans) {
            items.append((offset, dict, nil))
        }
        var xrefCount = 0
        for (at, object) in objects.enumerated() {
            guard case .dict(let dict) = object.value, PDFDocument.hasType(object.value, PDFName.xref) else { continue }
            xrefCount += 1
            items.append((object.offset, dict, at))
        }
        let order = PDFDocument.stableOrder(items.map { $0.offset })
        let sorted = order.map { items[$0] }
        var notes: [String] = []
        var noted = false
        var free = PDFXrefFree()
        for item in sorted.reversed() {
            guard let at = item.object else { continue }
            guard let numbers = xrefFreeIndex(objects[at]) else {
                if !noted {
                    notes.append("xref stream index skipped")
                    noted = true
                }
                continue
            }
            free = numbers
            break
        }
        return (sorted.map { $0.dict }, free, xrefCount, notes)
    }

    /// Indices that sort `keys` ascending and keep equal keys in their given order, as
    /// Python's `list.sort` does.
    static func stableOrder(_ keys: [Int]) -> [Int] {
        var order = Array(keys.indices)
        order.sort { a, b in keys[a] != keys[b] ? keys[a] < keys[b] : a < b }
        return order
    }
}

/// The free entries of one xref stream. The reference builds the set of free object numbers;
/// the pass asks about one number, so the rows are kept and read on demand.
struct PDFXrefFree {
    struct Section {
        var start: PDFInt
        var count: Int
        var firstRow: Int
    }

    var rows: [UInt8] = []
    var sections: [Section] = []
    var typeWidth = 0
    var rowWidth = 1

    /// True when an entry for `num` has type 0. A missing type field reads as type 1.
    func contains(_ num: PDFInt) -> Bool {
        if typeWidth == 0 { return false }
        for section in sections {
            guard let k = num.offset(from: section.start), k < section.count else { continue }
            let at = (section.firstRow + k) * rowWidth
            var zero = true
            var j = 0
            while j < typeWidth {
                if rows[at + j] != 0 {
                    zero = false
                    break
                }
                j += 1
            }
            if zero { return true }
        }
        return false
    }
}

extension PDFInt {
    /// `self - other` when both are non-negative and the difference is a non-negative `Int`.
    func offset(from other: PDFInt) -> Int? {
        if isNegative || other.isNegative { return nil }
        if let a = intValue, let b = other.intValue { return a >= b ? a - b : nil }
        let a = Array(description.utf8)
        let b = Array(other.description.utf8)
        if a.count < b.count { return nil }
        var digits: [UInt8] = []
        var borrow = 0
        var i = a.count - 1
        var j = b.count - 1
        while i >= 0 {
            var d = Int(a[i]) - 0x30 - borrow - (j >= 0 ? Int(b[j]) - 0x30 : 0)
            borrow = 0
            if d < 0 {
                d += 10
                borrow = 1
            }
            digits.append(UInt8(d))
            i -= 1
            j -= 1
        }
        if borrow != 0 { return nil }
        while digits.count > 1 && digits[digits.count - 1] == 0 { digits.removeLast() }
        if digits.count > 18 { return nil }
        var value = 0
        for d in digits.reversed() { value = value * 10 + Int(d) }
        return value
    }
}
