/// Sample planes, upsampling, and color conversion for the JPEG reader
/// (`jdcoefct.c` output side, `jdsample.c`, `jdcolor.c`).
///
/// libjpeg produces output a few rows at a time through a ring of row pointers. The
/// same samples come out of whole component planes: the context rows its upsampler
/// sees above the first row and below the last real row are copies of those rows.
extension JPEGDecoder {
    private struct BlockTarget {
        var needed: Bool
        var plane: UnsafeMutablePointer<UInt8>?
        var stride: Int
        var size: Int
        var quant: UnsafeMutablePointer<Int16>
        var mcuWidth: Int
        var mcuHeight: Int
        var mcuBlocks: Int
        var lastColWidth: Int
        var lastRowHeight: Int
        var v: Int
    }

    private func quantPointer(_ component: JPEGComponent) -> UnsafeMutablePointer<Int16> {
        let table = UnsafeMutablePointer<Int16>.allocate(capacity: 64)
        // A component no scan touched has no table; its multipliers stay zero.
        for i in 0..<64 { table[i] = component.quant.map { Int16(truncatingIfNeeded: $0[i]) } ?? 0 }
        return table
    }

    /// Run the entropy decoder and the inverse DCT; afterwards every needed component
    /// has its sample plane filled.
    func decodePlanes() throws {
        let workspace = UnsafeMutablePointer<Int32>.allocate(capacity: 64)
        workspace.update(repeating: 0, count: 64)
        defer { workspace.deallocate() }
        let limit = UnsafeMutablePointer<UInt8>.allocate(capacity: 1024)
        for i in 0..<1024 { limit[i] = JPEGIDCT.rangeLimit[i] }
        defer { limit.deallocate() }

        if !fullBuffer {
            let layout = scanLayout
            let targets = layout.components.map { ci -> BlockTarget in
                let c = components[ci]
                return BlockTarget(
                    needed: c.needed, plane: c.plane, stride: c.planeStride, size: c.scaledSize,
                    quant: quantPointer(c), mcuWidth: c.mcuWidth, mcuHeight: c.mcuHeight, mcuBlocks: c.mcuBlocks,
                    lastColWidth: c.lastColWidth, lastRowHeight: c.lastRowHeight, v: c.v)
            }
            defer { for target in targets { target.quant.deallocate() } }
            let lastRow = lastIMCURow
            let lastColumn = mcusPerRow - 1
            try decodeScans { iMCURow, yOffset, mcuColumn, blocks, empty in
                if empty { return }
                var blkn = 0
                for target in targets {
                    guard target.needed, let plane = target.plane else {
                        blkn += target.mcuBlocks
                        continue
                    }
                    let useful = mcuColumn < lastColumn ? target.mcuWidth : target.lastColWidth
                    let size = target.size
                    for yIndex in 0..<target.mcuHeight {
                        if iMCURow < lastRow || yOffset + yIndex < target.lastRowHeight {
                            let blockRow = iMCURow * target.v + yOffset + yIndex
                            let rowBase = plane + blockRow * size * target.stride
                            for xIndex in 0..<useful {
                                let out = rowBase + (mcuColumn * target.mcuWidth + xIndex) * size
                                let block = blocks + (blkn + xIndex) * 64
                                switch size {
                                case 8: JPEGIDCT.full(block, target.quant, out, target.stride, workspace)
                                case 4: JPEGIDCT.half(block, target.quant, out, target.stride, workspace)
                                case 2: JPEGIDCT.quarter(block, target.quant, out, target.stride, workspace)
                                default: out[0] = JPEGIDCT.single(block[0], target.quant[0], limit)
                                }
                            }
                        }
                        blkn += target.mcuWidth
                    }
                }
            }
            return
        }

        try decodeScans(nil)
        let plan = smoothingPlan()
        for (ci, component) in components.enumerated() where component.needed {
            guard let plane = component.plane, let coefficients = component.coefficients else { continue }
            let quant = quantPointer(component)
            defer { quant.deallocate() }
            let size = component.scaledSize
            let stride = component.planeStride
            let transform = { (blockRow: Int, blockColumn: Int, block: UnsafeMutablePointer<Int16>) in
                let out = plane + blockRow * size * stride + blockColumn * size
                switch size {
                case 8: JPEGIDCT.full(block, quant, out, stride, workspace)
                case 4: JPEGIDCT.half(block, quant, out, stride, workspace)
                case 2: JPEGIDCT.quarter(block, quant, out, stride, workspace)
                default: out[0] = JPEGIDCT.single(block[0], quant[0], limit)
                }
            }
            if let plan {
                smoothedBlocks(ci, plan, transform)
                continue
            }
            for blockRow in 0..<component.heightInBlocks {
                let blockBase = coefficients + blockRow * component.blocksPerRow * 64
                for blockColumn in 0..<component.widthInBlocks {
                    transform(blockRow, blockColumn, blockBase + blockColumn * 64)
                }
            }
        }
    }

    // MARK: Upsampling

    private enum Upsample {
        case full, h2v1Fancy, h1v2Fancy, h2v2Fancy
        /// Plain replication by whole factors.
        case replicate
    }

    private struct RowSource {
        var method: Upsample
        var plane: UnsafePointer<UInt8>
        var stride: Int
        var width: Int
        var height: Int
        var hExpand: Int
        var vExpand: Int
    }

    private func rowSource(_ component: JPEGComponent) -> RowSource {
        let hIn = component.h * component.scaledSize / minScaledSize
        let vIn = component.v * component.scaledSize / minScaledSize
        let fancy = minScaledSize > 1
        var method = Upsample.replicate
        if hIn == maxH, vIn == maxV {
            method = .full
        } else if hIn * 2 == maxH, vIn == maxV {
            if fancy, component.downsampledWidth > 2 { method = .h2v1Fancy }
        } else if hIn == maxH, vIn * 2 == maxV, fancy {
            method = .h1v2Fancy
        } else if hIn * 2 == maxH, vIn * 2 == maxV {
            if fancy, component.downsampledWidth > 2 { method = .h2v2Fancy }
        }
        return RowSource(
            method: method, plane: UnsafePointer(component.plane!), stride: component.planeStride,
            width: component.downsampledWidth, height: component.downsampledHeight, hExpand: maxH / hIn,
            vExpand: maxV / vIn)
    }

    /// Output row `y` of one component at full width. Returns a pointer into the plane
    /// when no work is needed, else `scratch`.
    @inline(__always)
    private func upsampledRow(_ source: RowSource, _ y: Int, _ width: Int, _ scratch: UnsafeMutablePointer<UInt8>)
        -> UnsafePointer<UInt8>
    {
        switch source.method {
        case .full:
            return source.plane + y * source.stride
        case .replicate:
            let row = source.plane + (y / source.vExpand) * source.stride
            let expand = source.hExpand
            if expand == 1 { return row }
            var x = 0
            var i = 0
            if expand == 2 {
                while x < width {
                    let value = row[i]
                    scratch[x] = value
                    scratch[x + 1] = value
                    x += 2
                    i += 1
                }
            } else {
                while x < width {
                    let value = row[i]
                    for _ in 0..<expand {
                        scratch[x] = value
                        x += 1
                    }
                    i += 1
                }
            }
            return UnsafePointer(scratch)
        case .h2v1Fancy:
            let row = source.plane + y * source.stride
            let n = source.width
            var value = Int(row[0])
            scratch[0] = UInt8(truncatingIfNeeded: value)
            scratch[1] = UInt8(truncatingIfNeeded: (value * 3 + Int(row[1]) + 2) >> 2)
            var i = 1
            while i < n - 1 {
                value = Int(row[i]) * 3
                scratch[2 * i] = UInt8(truncatingIfNeeded: (value + Int(row[i - 1]) + 1) >> 2)
                scratch[2 * i + 1] = UInt8(truncatingIfNeeded: (value + Int(row[i + 1]) + 2) >> 2)
                i += 1
            }
            value = Int(row[n - 1])
            scratch[2 * n - 2] = UInt8(truncatingIfNeeded: (value * 3 + Int(row[n - 2]) + 1) >> 2)
            scratch[2 * n - 1] = UInt8(truncatingIfNeeded: value)
            return UnsafePointer(scratch)
        case .h1v2Fancy:
            let inRow = y >> 1
            let upper = y & 1 == 0
            let other = upper ? max(inRow - 1, 0) : min(inRow + 1, source.height - 1)
            let row0 = source.plane + inRow * source.stride
            let row1 = source.plane + other * source.stride
            let bias = upper ? 1 : 2
            for x in 0..<source.width {
                scratch[x] = UInt8(truncatingIfNeeded: (Int(row0[x]) * 3 + Int(row1[x]) + bias) >> 2)
            }
            return UnsafePointer(scratch)
        case .h2v2Fancy:
            let inRow = y >> 1
            let other = y & 1 == 0 ? max(inRow - 1, 0) : min(inRow + 1, source.height - 1)
            let row0 = source.plane + inRow * source.stride
            let row1 = source.plane + other * source.stride
            let n = source.width
            var this = Int(row0[0]) * 3 + Int(row1[0])
            var next = Int(row0[1]) * 3 + Int(row1[1])
            scratch[0] = UInt8(truncatingIfNeeded: (this * 4 + 8) >> 4)
            scratch[1] = UInt8(truncatingIfNeeded: (this * 3 + next + 7) >> 4)
            var last = this
            this = next
            var i = 2
            while i < n {
                next = Int(row0[i]) * 3 + Int(row1[i])
                scratch[2 * i - 2] = UInt8(truncatingIfNeeded: (this * 3 + last + 8) >> 4)
                scratch[2 * i - 1] = UInt8(truncatingIfNeeded: (this * 3 + next + 7) >> 4)
                last = this
                this = next
                i += 1
            }
            scratch[2 * n - 2] = UInt8(truncatingIfNeeded: (this * 3 + last + 8) >> 4)
            scratch[2 * n - 1] = UInt8(truncatingIfNeeded: (this * 4 + 7) >> 4)
            return UnsafePointer(scratch)
        }
    }

    // MARK: Color

    /// Fixed-point YCbCr to RGB terms (`build_ycc_rgb_table`).
    private static let colorTables: (crR: [Int32], cbB: [Int32], crG: [Int32], cbG: [Int32]) = {
        var crR = [Int32](repeating: 0, count: 256)
        var cbB = [Int32](repeating: 0, count: 256)
        var crG = [Int32](repeating: 0, count: 256)
        var cbG = [Int32](repeating: 0, count: 256)
        for i in 0..<256 {
            let x = i - 128
            crR[i] = Int32((91881 * x + 32768) >> 16)
            cbB[i] = Int32((116130 * x + 32768) >> 16)
            crG[i] = Int32(-46802 * x)
            cbG[i] = Int32(-22554 * x + 32768)
        }
        return (crR, cbB, crG, cbG)
    }()

    /// Clamp to 0...255 for indexes -256...767, offset by 256.
    private static let clampTable: [UInt8] = (0..<1024).map { UInt8(min(max($0 - 256, 0), 255)) }

    enum Output {
        /// One channel. Luma of a YCbCr file, or the weighted sum of an RGB one.
        case gray
        /// Pillow's native mode for the file: "L", "RGB", or "CMYK".
        case native
    }

    /// Interleaved output rows. CMYK comes out the way Pillow stores it, with every
    /// channel inverted from what the file holds.
    func render(_ output: Output) -> (pixels: [UInt8], channels: Int) {
        let width = outputWidth
        let height = outputHeight
        let sources = components.enumerated().map { $0.element.needed ? rowSource($0.element) : nil }
        let scratchWidth = width + 4 * maxH + 16
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: scratchWidth * 4)
        defer { scratch.deallocate() }

        enum Kind {
            case copyFirst, ycc, rgbToGray, rgb, cmyk, ycck
        }
        let kind: Kind
        let channels: Int
        switch (colorSpace, output) {
        case (.grayscale, _), (.ycbcr, .gray):
            kind = .copyFirst
            channels = 1
        case (.rgb, .gray):
            kind = .rgbToGray
            channels = 1
        case (.ycbcr, .native):
            kind = .ycc
            channels = 3
        case (.rgb, .native):
            kind = .rgb
            channels = 3
        case (.cmyk, _):
            kind = .cmyk
            channels = 4
        case (.ycck, _):
            kind = .ycck
            channels = 4
        }

        var pixels = [UInt8](repeating: 0, count: width * height * channels)
        let tables = Self.colorTables
        pixels.withUnsafeMutableBufferPointer { buffer in
            tables.crR.withUnsafeBufferPointer { crR in
                tables.cbB.withUnsafeBufferPointer { cbB in
                    tables.crG.withUnsafeBufferPointer { crG in
                        tables.cbG.withUnsafeBufferPointer { cbG in
                            Self.clampTable.withUnsafeBufferPointer { clampBuffer in
                                let clamp = clampBuffer.baseAddress! + 256
                                var out = buffer.baseAddress!
                                for y in 0..<height {
                                    let p0 = upsampledRow(sources[0]!, y, width, scratch)
                                    switch kind {
                                    case .copyFirst:
                                        out.update(from: p0, count: width)
                                    case .rgbToGray:
                                        let p1 = upsampledRow(sources[1]!, y, width, scratch + scratchWidth)
                                        let p2 = upsampledRow(sources[2]!, y, width, scratch + 2 * scratchWidth)
                                        for x in 0..<width {
                                            let sum = 19595 * Int(p0[x]) + 38470 * Int(p1[x]) + 7471 * Int(p2[x]) + 32768
                                            out[x] = UInt8(truncatingIfNeeded: sum >> 16)
                                        }
                                    case .rgb:
                                        let p1 = upsampledRow(sources[1]!, y, width, scratch + scratchWidth)
                                        let p2 = upsampledRow(sources[2]!, y, width, scratch + 2 * scratchWidth)
                                        for x in 0..<width {
                                            out[3 * x] = p0[x]
                                            out[3 * x + 1] = p1[x]
                                            out[3 * x + 2] = p2[x]
                                        }
                                    case .ycc:
                                        let p1 = upsampledRow(sources[1]!, y, width, scratch + scratchWidth)
                                        let p2 = upsampledRow(sources[2]!, y, width, scratch + 2 * scratchWidth)
                                        for x in 0..<width {
                                            let luma = Int(p0[x])
                                            let cb = Int(p1[x])
                                            let cr = Int(p2[x])
                                            out[3 * x] = clamp[luma + Int(crR[cr])]
                                            out[3 * x + 1] = clamp[luma + Int((cbG[cb] + crG[cr]) >> 16)]
                                            out[3 * x + 2] = clamp[luma + Int(cbB[cb])]
                                        }
                                    case .cmyk:
                                        let p1 = upsampledRow(sources[1]!, y, width, scratch + scratchWidth)
                                        let p2 = upsampledRow(sources[2]!, y, width, scratch + 2 * scratchWidth)
                                        let p3 = upsampledRow(sources[3]!, y, width, scratch + 3 * scratchWidth)
                                        for x in 0..<width {
                                            out[4 * x] = ~p0[x]
                                            out[4 * x + 1] = ~p1[x]
                                            out[4 * x + 2] = ~p2[x]
                                            out[4 * x + 3] = ~p3[x]
                                        }
                                    case .ycck:
                                        // libjpeg yields 255 minus the RGB value; Pillow inverts it back.
                                        let p1 = upsampledRow(sources[1]!, y, width, scratch + scratchWidth)
                                        let p2 = upsampledRow(sources[2]!, y, width, scratch + 2 * scratchWidth)
                                        let p3 = upsampledRow(sources[3]!, y, width, scratch + 3 * scratchWidth)
                                        for x in 0..<width {
                                            let luma = Int(p0[x])
                                            let cb = Int(p1[x])
                                            let cr = Int(p2[x])
                                            out[4 * x] = clamp[luma + Int(crR[cr])]
                                            out[4 * x + 1] = clamp[luma + Int((cbG[cb] + crG[cr]) >> 16)]
                                            out[4 * x + 2] = clamp[luma + Int(cbB[cb])]
                                            out[4 * x + 3] = ~p3[x]
                                        }
                                    }
                                    out += width * channels
                                }
                            }
                        }
                    }
                }
            }
        }
        return (pixels, channels)
    }
}
