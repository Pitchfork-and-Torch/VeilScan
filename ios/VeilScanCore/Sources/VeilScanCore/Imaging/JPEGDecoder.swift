import Foundation

/// Why a JPEG could not be read. Turned into Pillow's wording at the public boundary.
enum JPEGFault: Error {
    /// libjpeg reported a fatal error.
    case broken
    /// The file ended while the decoder still needed input.
    case truncated(unprocessed: Int)
    /// A coding process this reader leaves out.
    case unsupported(String)
}

enum JPEGColorSpace {
    case grayscale, ycbcr, rgb, cmyk, ycck
}

struct JPEGComponent {
    var id = 0
    var h = 0
    var v = 0
    var quantIndex = 0
    var dcTable = 0
    var acTable = 0
    var widthInBlocks = 0
    var heightInBlocks = 0
    /// Samples per block side after the inverse DCT: 1, 2, 4, or 8.
    var scaledSize = 8
    var downsampledWidth = 0
    var downsampledHeight = 0
    var needed = true
    /// Copied from the table slot when the component first appears in a scan.
    var quant: [UInt16]?

    // Set per scan.
    var mcuWidth = 0
    var mcuHeight = 0
    var mcuBlocks = 0
    var lastColWidth = 0
    var lastRowHeight = 0

    /// Block grid padded to whole MCUs.
    var blocksPerRow = 0
    var blockRows = 0
    var coefficients: UnsafeMutablePointer<Int16>?
    var plane: UnsafeMutablePointer<UInt8>?
    var planeStride = 0
    var planeRows = 0
}

/// JPEG decoder state machine, following libjpeg-turbo step for step: marker parsing
/// (`jdmarker.c`), scan setup (`jdinput.c`), and the coefficient controller
/// (`jdcoefct.c`). The input can be fed in fixed steps, as Pillow feeds it, or as a
/// whole file with libjpeg's stdio rule that a missing end marker is supplied.
final class JPEGDecoder {
    enum Feed {
        /// Input arrives in steps of this many bytes; running dry at the end of the
        /// file is an error unless every row is already decoded.
        case stepped(Int)
        /// The whole file is visible and an end marker is assumed after it.
        case whole
    }

    private let storage: UnsafeMutablePointer<UInt8>
    private let length: Int
    private let step: Int
    let bit: UnsafeMutablePointer<JPEGBitState>
    private var pendingSkip = 0

    // Marker reader.
    private var sawSOI = false
    private var sawSOF = false
    private(set) var progressive = false
    private var lossless = false
    private var arithmetic = false
    private(set) var precision = 0
    private(set) var imageWidth = 0
    private(set) var imageHeight = 0
    var components: [JPEGComponent] = []
    private var restartInterval = 0
    private var sawJFIF = false
    private var sawAdobe = false
    private var adobeTransform = 0
    private(set) var quantTables = [[UInt16]?](repeating: nil, count: 4)
    private var dcHuffman = [(bits: [UInt8], values: [UInt8])?](repeating: nil, count: 4)
    private var acHuffman = [(bits: [UInt8], values: [UInt8])?](repeating: nil, count: 4)

    // Current scan.
    private var scanComponents: [Int] = []
    private var ss = 0
    private var se = 0
    private var ah = 0
    private var al = 0
    private var inputScanNumber = 0
    var scanCount: Int { inputScanNumber }
    /// Last iMCU row that still had entropy data when it was read (`last_good_iMCU_row`).
    private(set) var lastGoodIMCURow = 0
    private var nextRestartNum = 0
    private(set) var mcusPerRow = 0
    private var mcuRowsInScan = 0
    private var blocksInMCU = 0
    private var mcuMembership = [Int](repeating: 0, count: 10)

    // Input controller.
    private var inHeaders = true
    private var eoiReached = false
    private(set) var hasMultipleScans = false
    private(set) var maxH = 1
    private(set) var maxV = 1
    private var totalIMCURows = 0
    private(set) var colorSpace = JPEGColorSpace.ycbcr

    // Output geometry, set by `start`.
    private(set) var minScaledSize = 8
    private(set) var outputWidth = 0
    private(set) var outputHeight = 0
    private(set) var fullBuffer = false

    // Entropy decoder.
    private var restartsToGo = 0
    private let lastDC: UnsafeMutablePointer<Int32>
    private var eobRun: UInt32 = 0
    private var dcDerived = [JPEGHuffmanTable?](repeating: nil, count: 4)
    private var acDerived = [JPEGHuffmanTable?](repeating: nil, count: 4)
    private let mcuBlocks: UnsafeMutablePointer<JPEGMCUBlock>
    private let blockPointers: UnsafeMutablePointer<UnsafeMutablePointer<Int16>>
    private let mcuBuffer: UnsafeMutablePointer<Int16>
    private let natural: UnsafeMutablePointer<Int>
    private let dcScratch: UnsafeMutablePointer<Int32>
    private let newPositions: UnsafeMutablePointer<Int>
    /// Successive approximation state per component and coefficient (`coef_bits`), and
    /// the same for the scan before (`coef_bits` second half).
    private(set) var coefBits: [[Int]] = []
    private(set) var previousCoefBits: [[Int]] = []

    init(_ data: [UInt8], feed: Feed) {
        // A few spare bytes so unaligned eight byte loads near the end stay in bounds.
        let padding = 64
        let total: Int
        switch feed {
        case .stepped(let size):
            total = data.count
            step = size
        case .whole:
            // libjpeg's stdio source hands out FF D9 pairs once the file is exhausted.
            total = data.count + 2 * 70_000
            step = Int.max
        }
        length = total
        let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: total + padding)
        data.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { bytes.update(from: base, count: source.count) }
        }
        var i = data.count
        while i < total {
            bytes[i] = 0xFF
            bytes[i + 1] = 0xD9
            i += 2
        }
        (bytes + total).update(repeating: 0, count: padding)
        storage = bytes

        bit = .allocate(capacity: 1)
        bit.initialize(to: JPEGBitState(base: UnsafePointer(bytes)))
        bit.pointee.limit = min(total, step)
        emptyWholeInput = step == Int.max && data.isEmpty
        lastDC = .allocate(capacity: 4)
        lastDC.update(repeating: 0, count: 4)
        mcuBlocks = .allocate(capacity: 10)
        blockPointers = .allocate(capacity: 10)
        mcuBuffer = .allocate(capacity: 10 * 64)
        natural = .allocate(capacity: JPEGTables.naturalOrder.count)
        dcScratch = .allocate(capacity: 4)
        newPositions = .allocate(capacity: 64)
        for (i, value) in JPEGTables.naturalOrder.enumerated() { natural[i] = value }
        for i in 0..<10 { blockPointers[i] = mcuBuffer + i * 64 }
    }

    private let emptyWholeInput: Bool

    deinit {
        for component in components {
            component.coefficients?.deallocate()
            component.plane?.deallocate()
        }
        storage.deallocate()
        bit.deallocate()
        lastDC.deallocate()
        mcuBlocks.deallocate()
        blockPointers.deallocate()
        mcuBuffer.deallocate()
        natural.deallocate()
        dcScratch.deallocate()
        newPositions.deallocate()
    }

    // MARK: Input feed

    /// The decoder asked for bytes that are not visible yet.
    private func suspend() throws {
        let limit = bit.pointee.limit
        if limit >= length {
            if step == Int.max { throw JPEGFault.broken }
            throw JPEGFault.truncated(unprocessed: length - bit.pointee.pos)
        }
        bit.pointee.limit = min(length, limit + step)
        if pendingSkip > 0 {
            let n = min(pendingSkip, bit.pointee.limit - bit.pointee.pos)
            bit.pointee.pos += n
            pendingSkip -= n
        }
    }

    private func skip(_ count: Int) {
        let available = bit.pointee.limit - bit.pointee.pos
        if count > available {
            pendingSkip = count - available
            bit.pointee.pos = bit.pointee.limit
        } else {
            bit.pointee.pos += count
        }
    }

    private struct Cursor {
        var p: Int
        let limit: Int
        let base: UnsafePointer<UInt8>

        mutating func byte() -> Int? {
            if p >= limit { return nil }
            p += 1
            return Int(base[p - 1])
        }

        mutating func word() -> Int? {
            guard let high = byte(), let low = byte() else { return nil }
            return high << 8 | low
        }
    }

    private func cursor() -> Cursor {
        Cursor(p: bit.pointee.pos, limit: bit.pointee.limit, base: bit.pointee.base)
    }

    // MARK: Markers

    private enum MarkerStop {
        case sos, eoi, suspended
    }

    private func firstMarker() throws -> Bool {
        var c = cursor()
        guard let a = c.byte(), let b = c.byte() else { return false }
        if a != 0xFF || b != 0xD8 { throw JPEGFault.broken }
        bit.pointee.unreadMarker = b
        bit.pointee.pos = c.p
        return true
    }

    private func nextMarker() -> Bool {
        var c = cursor()
        while true {
            guard var value = c.byte() else { return false }
            while value != 0xFF {
                bit.pointee.pos = c.p
                guard let next = c.byte() else { return false }
                value = next
            }
            repeat {
                guard let next = c.byte() else { return false }
                value = next
            } while value == 0xFF
            if value != 0 {
                bit.pointee.unreadMarker = value
                bit.pointee.pos = c.p
                return true
            }
            bit.pointee.pos = c.p
        }
    }

    private func getSOI() throws {
        if sawSOI { throw JPEGFault.broken }
        restartInterval = 0
        sawJFIF = false
        sawAdobe = false
        adobeTransform = 0
        sawSOI = true
    }

    private func getSOF(progressive isProgressive: Bool, lossless isLossless: Bool, arithmetic isArithmetic: Bool)
        throws -> Bool
    {
        if sawSOF { throw JPEGFault.broken }
        progressive = isProgressive
        lossless = isLossless
        arithmetic = isArithmetic
        var c = cursor()
        guard let length = c.word(), let bits = c.byte(), let height = c.word(), let width = c.word(),
            let count = c.byte()
        else { return false }
        precision = bits
        imageHeight = height
        imageWidth = width
        if height <= 0 || width <= 0 || count <= 0 { throw JPEGFault.broken }
        if length - 8 != count * 3 { throw JPEGFault.broken }
        var list: [JPEGComponent] = []
        for _ in 0..<count {
            guard let id = c.byte(), let sampling = c.byte(), let table = c.byte() else { return false }
            var component = JPEGComponent()
            component.id = id
            component.h = sampling >> 4
            component.v = sampling & 15
            component.quantIndex = table
            list.append(component)
        }
        components = list
        sawSOF = true
        bit.pointee.pos = c.p
        return true
    }

    private func getSOS() throws -> Bool {
        if !sawSOF { throw JPEGFault.broken }
        var c = cursor()
        guard let length = c.word(), let count = c.byte() else { return false }
        if length != count * 2 + 6 || count < 1 || count > 4 { throw JPEGFault.broken }
        // libjpeg indexes the per-scan list by component number, so a component already
        // named in this scan can still match. libjpeg-turbo requires the slot to be free.
        var slots = [Int?](repeating: nil, count: 4)
        for i in 0..<count {
            guard let id = c.byte(), let tables = c.byte() else { return false }
            var found = -1
            // libjpeg 6b takes the first component with the id and lets a scan name one
            // component twice; its blocks are then decoded twice into the same storage.
            let classic = step == Int.max
            for ci in 0..<min(components.count, 4) where id == components[ci].id && (classic || slots[ci] == nil) {
                found = ci
                break
            }
            if found < 0 { throw JPEGFault.broken }
            slots[i] = found
            components[found].dcTable = tables >> 4
            components[found].acTable = tables & 15
            if !classic {
                for earlier in 0..<i where slots[earlier] == found { throw JPEGFault.broken }
            }
        }
        guard let start = c.byte(), let end = c.byte(), let approximation = c.byte() else { return false }
        scanComponents = (0..<count).map { slots[$0]! }
        ss = start
        se = end
        ah = approximation >> 4
        al = approximation & 15
        nextRestartNum = 0
        inputScanNumber += 1
        bit.pointee.pos = c.p
        return true
    }

    private func getDAC() throws -> Bool {
        var c = cursor()
        guard var length = c.word() else { return false }
        length -= 2
        while length > 0 {
            guard let index = c.byte(), let value = c.byte() else { return false }
            length -= 2
            if index >= 32 { throw JPEGFault.broken }
            if index < 16, value & 0x0F > value >> 4 { throw JPEGFault.broken }
        }
        if length != 0 { throw JPEGFault.broken }
        bit.pointee.pos = c.p
        return true
    }

    private func getDHT() throws -> Bool {
        var c = cursor()
        guard var length = c.word() else { return false }
        length -= 2
        while length > 16 {
            guard var index = c.byte() else { return false }
            var bits = [UInt8](repeating: 0, count: 17)
            var count = 0
            for i in 1...16 {
                guard let value = c.byte() else { return false }
                bits[i] = UInt8(value)
                count += value
            }
            length -= 17
            if count > 256 || count > length { throw JPEGFault.broken }
            var values = [UInt8](repeating: 0, count: 256)
            for i in 0..<count {
                guard let value = c.byte() else { return false }
                values[i] = UInt8(value)
            }
            length -= count
            if index & 0x10 != 0 {
                index -= 0x10
                if index >= 4 { throw JPEGFault.broken }
                acHuffman[index] = (bits, values)
            } else {
                if index >= 4 { throw JPEGFault.broken }
                dcHuffman[index] = (bits, values)
            }
        }
        if length != 0 { throw JPEGFault.broken }
        bit.pointee.pos = c.p
        return true
    }

    private func getDQT() throws -> Bool {
        var c = cursor()
        guard var length = c.word() else { return false }
        length -= 2
        while length > 0 {
            guard let head = c.byte() else { return false }
            let wide = head >> 4 != 0
            let index = head & 0x0F
            if index >= 4 { throw JPEGFault.broken }
            var table = quantTables[index] ?? [UInt16](repeating: 0, count: 64)
            for i in 0..<64 {
                guard let value = wide ? c.word() : c.byte() else {
                    quantTables[index] = table
                    return false
                }
                table[JPEGTables.naturalOrder[i]] = UInt16(value)
            }
            quantTables[index] = table
            length -= wide ? 129 : 65
        }
        if length != 0 { throw JPEGFault.broken }
        bit.pointee.pos = c.p
        return true
    }

    private func getDRI() throws -> Bool {
        var c = cursor()
        guard let length = c.word() else { return false }
        if length != 4 { throw JPEGFault.broken }
        guard let interval = c.word() else { return false }
        restartInterval = interval
        bit.pointee.pos = c.p
        return true
    }

    /// APP0 and APP14 carry the color space hints (`get_interesting_appn`).
    private func getColorHint(_ marker: Int) -> Bool {
        var c = cursor()
        guard var length = c.word() else { return false }
        length -= 2
        let take = length >= 14 ? 14 : max(0, length)
        var head = [Int](repeating: 0, count: 14)
        for i in 0..<take {
            guard let value = c.byte() else { return false }
            head[i] = value
        }
        length -= take
        if marker == 0xE0 {
            if take >= 14, head[0] == 0x4A, head[1] == 0x46, head[2] == 0x49, head[3] == 0x46, head[4] == 0 {
                sawJFIF = true
            }
        } else if take >= 12, head[0] == 0x41, head[1] == 0x64, head[2] == 0x6F, head[3] == 0x62, head[4] == 0x65 {
            sawAdobe = true
            adobeTransform = head[11]
        }
        bit.pointee.pos = c.p
        if length > 0 { skip(length) }
        return true
    }

    private func skipVariable() -> Bool {
        var c = cursor()
        guard let length = c.word() else { return false }
        bit.pointee.pos = c.p
        if length - 2 > 0 { skip(length - 2) }
        return true
    }

    private func readMarkers() throws -> MarkerStop {
        while true {
            if bit.pointee.unreadMarker == 0 {
                if !sawSOI {
                    if try !firstMarker() { return .suspended }
                } else if !nextMarker() {
                    return .suspended
                }
            }
            let marker = bit.pointee.unreadMarker
            switch marker {
            case 0xD8:
                try getSOI()
            case 0xC0, 0xC1:
                if try !getSOF(progressive: false, lossless: false, arithmetic: false) { return .suspended }
            case 0xC2:
                if try !getSOF(progressive: true, lossless: false, arithmetic: false) { return .suspended }
            case 0xC3:
                if try !getSOF(progressive: false, lossless: true, arithmetic: false) { return .suspended }
            case 0xC9:
                if try !getSOF(progressive: false, lossless: false, arithmetic: true) { return .suspended }
            case 0xCA:
                if try !getSOF(progressive: true, lossless: false, arithmetic: true) { return .suspended }
            case 0xCB:
                if try !getSOF(progressive: false, lossless: true, arithmetic: true) { return .suspended }
            case 0xC5, 0xC6, 0xC7, 0xC8, 0xCD, 0xCE, 0xCF:
                throw JPEGFault.broken
            case 0xDA:
                if try !getSOS() { return .suspended }
                bit.pointee.unreadMarker = 0
                return .sos
            case 0xD9:
                bit.pointee.unreadMarker = 0
                return .eoi
            case 0xCC:
                // The libjpeg 6b build behind jpeglib leaves arithmetic coding out, so a
                // DAC marker is skipped there and its contents are never checked.
                if step == Int.max {
                    if !skipVariable() { return .suspended }
                } else if try !getDAC() {
                    return .suspended
                }
            case 0xC4:
                if try !getDHT() { return .suspended }
            case 0xDB:
                if try !getDQT() { return .suspended }
            case 0xDD:
                if try !getDRI() { return .suspended }
            case 0xE0, 0xEE:
                if !getColorHint(marker) { return .suspended }
            case 0xE1...0xED, 0xEF, 0xFE, 0xDC:
                if !skipVariable() { return .suspended }
            case 0xD0...0xD7, 0x01:
                break
            default:
                throw JPEGFault.broken
            }
            bit.pointee.unreadMarker = 0
        }
    }

    private func readRestartMarker() -> Bool {
        if bit.pointee.unreadMarker == 0 {
            if !nextMarker() { return false }
        }
        if bit.pointee.unreadMarker == 0xD0 + nextRestartNum {
            bit.pointee.unreadMarker = 0
        } else if !resyncToRestart(nextRestartNum) {
            return false
        }
        nextRestartNum = (nextRestartNum + 1) & 7
        return true
    }

    /// `jpeg_resync_to_restart`: decide whether an unexpected marker is ahead of or
    /// behind the restart the decoder wanted.
    private func resyncToRestart(_ desired: Int) -> Bool {
        var marker = bit.pointee.unreadMarker
        while true {
            let action: Int
            if marker < 0xC0 {
                action = 2
            } else if marker < 0xD0 || marker > 0xD7 {
                action = 3
            } else if marker == 0xD0 + ((desired + 1) & 7) || marker == 0xD0 + ((desired + 2) & 7) {
                action = 3
            } else if marker == 0xD0 + ((desired - 1) & 7) || marker == 0xD0 + ((desired - 2) & 7) {
                action = 2
            } else {
                action = 1
            }
            switch action {
            case 1:
                bit.pointee.unreadMarker = 0
                return true
            case 2:
                if !nextMarker() { return false }
                marker = bit.pointee.unreadMarker
            default:
                return true
            }
        }
    }

    // MARK: Header

    /// Read up to the first start of scan (`jpeg_read_header`). A stream that holds
    /// only tables is followed by another read, as Pillow does.
    func readHeader() throws {
        // An empty stdio source is an error, not a supplied end marker.
        if emptyWholeInput { throw JPEGFault.broken }
        while true {
            let stop = try readMarkers()
            switch stop {
            case .suspended:
                try suspend()
            case .sos:
                try initialSetup()
                inHeaders = false
                chooseColorSpace()
                return
            case .eoi:
                if sawSOF { throw JPEGFault.broken }
                if step == Int.max { throw JPEGFault.broken }
                sawSOI = false
                inputScanNumber = 0
                components = []
            }
        }
    }

    private static func ceilDiv(_ a: Int, _ b: Int) -> Int { (a + b - 1) / b }

    private func initialSetup() throws {
        if imageHeight > 65500 || imageWidth > 65500 { throw JPEGFault.broken }
        if lossless {
            if precision < 2 || precision > 16 { throw JPEGFault.broken }
        } else if precision != 8 && precision != 12 {
            throw JPEGFault.broken
        }
        if components.count > 10 { throw JPEGFault.broken }
        maxH = 1
        maxV = 1
        for component in components {
            if component.h <= 0 || component.h > 4 || component.v <= 0 || component.v > 4 {
                throw JPEGFault.broken
            }
            maxH = max(maxH, component.h)
            maxV = max(maxV, component.v)
        }
        for ci in 0..<components.count {
            let h = components[ci].h
            let v = components[ci].v
            components[ci].scaledSize = 8
            components[ci].widthInBlocks = Self.ceilDiv(imageWidth * h, maxH * 8)
            components[ci].heightInBlocks = Self.ceilDiv(imageHeight * v, maxV * 8)
            components[ci].downsampledWidth = Self.ceilDiv(imageWidth * h, maxH)
            components[ci].downsampledHeight = Self.ceilDiv(imageHeight * v, maxV)
            components[ci].needed = true
            components[ci].quant = nil
        }
        totalIMCURows = Self.ceilDiv(imageHeight, maxV * 8)
        hasMultipleScans = scanComponents.count < components.count || progressive
    }

    /// `default_decompress_parms`: guess the color space from the component count and
    /// the JFIF and Adobe markers.
    private func chooseColorSpace() {
        switch components.count {
        case 1:
            colorSpace = .grayscale
        case 3:
            if sawJFIF {
                colorSpace = .ycbcr
            } else if sawAdobe {
                colorSpace = adobeTransform == 0 ? .rgb : .ycbcr
            } else {
                let ids = components.map(\.id)
                colorSpace = ids == [0x52, 0x47, 0x42] ? .rgb : .ycbcr
            }
        case 4:
            if sawAdobe {
                colorSpace = adobeTransform == 0 ? .cmyk : .ycck
            } else {
                colorSpace = .cmyk
            }
        default:
            colorSpace = .ycbcr
        }
    }

    // MARK: Start

    /// Choose output geometry and set up the first scan (`jpeg_start_decompress`, or
    /// `jpeg_read_coefficients` when `coefficientsOnly`).
    ///
    /// - Parameters:
    ///   - denominator: 1, 2, 4, or 8.
    ///   - grayOutput: Decode luma only.
    func start(denominator: Int, grayOutput: Bool, coefficientsOnly: Bool) throws {
        if arithmetic { throw JPEGFault.unsupported("arithmetic-coded JPEG is not supported") }
        if lossless { throw JPEGFault.unsupported("lossless JPEG is not supported") }
        if precision != 8 { throw JPEGFault.unsupported("\(precision)-bit JPEG is not supported") }

        minScaledSize = 8 / denominator
        outputWidth = Self.ceilDiv(imageWidth * minScaledSize, 8)
        outputHeight = Self.ceilDiv(imageHeight * minScaledSize, 8)
        for ci in 0..<components.count {
            let h = components[ci].h
            let v = components[ci].v
            var size = minScaledSize
            // Chroma is scaled up in the inverse DCT rather than upsampled where it can be.
            while size < 8, (maxH * minScaledSize) % (h * size * 2) == 0, (maxV * minScaledSize) % (v * size * 2) == 0 {
                size *= 2
            }
            components[ci].scaledSize = size
            components[ci].downsampledWidth = Self.ceilDiv(imageWidth * h * size, maxH * 8)
            components[ci].downsampledHeight = Self.ceilDiv(imageHeight * v * size, maxV * 8)
        }

        if !coefficientsOnly {
            if grayOutput, colorSpace == .ycbcr {
                for ci in 1..<components.count { components[ci].needed = false }
            }
            // Sampling ratios the upsampler has no method for are fatal.
            for component in components where component.needed {
                let hIn = component.h * component.scaledSize / minScaledSize
                let vIn = component.v * component.scaledSize / minScaledSize
                if maxH % hIn != 0 || maxV % vIn != 0 { throw JPEGFault.broken }
            }
        }

        // jpeglib reads coefficients through a full decompress start, and libjpeg
        // rejects sampling ratios the upsampler cannot express as integers.
        if coefficientsOnly {
            for component in components {
                if maxH % component.h != 0 || maxV % component.v != 0 { throw JPEGFault.broken }
            }
        }

        fullBuffer = hasMultipleScans || coefficientsOnly
        for ci in 0..<components.count {
            let h = components[ci].h
            let v = components[ci].v
            components[ci].blocksPerRow = Self.ceilDiv(components[ci].widthInBlocks, h) * h
            components[ci].blockRows = Self.ceilDiv(components[ci].heightInBlocks, v) * v
        }
        if fullBuffer {
            for ci in 0..<components.count {
                let count = components[ci].blocksPerRow * components[ci].blockRows * 64
                let buffer = UnsafeMutablePointer<Int16>.allocate(capacity: count)
                buffer.update(repeating: 0, count: count)
                components[ci].coefficients = buffer
            }
        }
        if !coefficientsOnly { allocatePlanes() }

        if progressive {
            coefBits = [[Int]](repeating: [Int](repeating: -1, count: 64), count: components.count)
            previousCoefBits = coefBits
        } else if step != Int.max {
            // libjpeg-turbo falls back to the standard tables; the older library that the
            // coefficient reader follows does not.
            if dcHuffman[0] == nil { dcHuffman[0] = (JPEGTables.dcLuminanceBits, padded(JPEGTables.dcValues)) }
            if acHuffman[0] == nil {
                acHuffman[0] = (JPEGTables.acLuminanceBits, padded(JPEGTables.acLuminanceValues))
            }
            if dcHuffman[1] == nil { dcHuffman[1] = (JPEGTables.dcChrominanceBits, padded(JPEGTables.dcValues)) }
            if acHuffman[1] == nil {
                acHuffman[1] = (JPEGTables.acChrominanceBits, padded(JPEGTables.acChrominanceValues))
            }
        }
        try startInputPass()
    }

    private func padded(_ values: [UInt8]) -> [UInt8] {
        values + [UInt8](repeating: 0, count: 256 - values.count)
    }

    private func allocatePlanes() {
        for ci in 0..<components.count where components[ci].needed {
            let size = components[ci].scaledSize
            let stride = components[ci].blocksPerRow * size
            let rows = components[ci].blockRows * size
            // Undecoded blocks are all zero, and a zero block is flat mid-gray.
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: stride * rows + 16)
            buffer.update(repeating: 128, count: stride * rows + 16)
            components[ci].plane = buffer
            components[ci].planeStride = stride
            components[ci].planeRows = rows
        }
    }

    // MARK: Scans

    private func startInputPass() throws {
        try perScanSetup()
        for ci in scanComponents where components[ci].quant == nil {
            let index = components[ci].quantIndex
            guard index < 4, let table = quantTables[index] else { throw JPEGFault.broken }
            components[ci].quant = table
        }
        if progressive {
            try startProgressivePass()
        } else {
            try startSequentialPass()
        }
    }

    private func perScanSetup() throws {
        if scanComponents.count == 1 {
            let ci = scanComponents[0]
            mcusPerRow = components[ci].widthInBlocks
            mcuRowsInScan = components[ci].heightInBlocks
            components[ci].mcuWidth = 1
            components[ci].mcuHeight = 1
            components[ci].mcuBlocks = 1
            components[ci].lastColWidth = 1
            let rest = components[ci].heightInBlocks % components[ci].v
            components[ci].lastRowHeight = rest == 0 ? components[ci].v : rest
            blocksInMCU = 1
            mcuMembership[0] = 0
        } else {
            mcusPerRow = Self.ceilDiv(imageWidth, maxH * 8)
            mcuRowsInScan = Self.ceilDiv(imageHeight, maxV * 8)
            blocksInMCU = 0
            for (index, ci) in scanComponents.enumerated() {
                let h = components[ci].h
                let v = components[ci].v
                components[ci].mcuWidth = h
                components[ci].mcuHeight = v
                components[ci].mcuBlocks = h * v
                let restW = components[ci].widthInBlocks % h
                components[ci].lastColWidth = restW == 0 ? h : restW
                let restH = components[ci].heightInBlocks % v
                components[ci].lastRowHeight = restH == 0 ? v : restH
                if blocksInMCU + h * v > 10 { throw JPEGFault.broken }
                for _ in 0..<h * v {
                    mcuMembership[blocksInMCU] = index
                    blocksInMCU += 1
                }
            }
        }
    }

    private func derive(_ tables: [(bits: [UInt8], values: [UInt8])?], _ index: Int, isDC: Bool) throws
        -> JPEGHuffmanTable
    {
        guard index < 4, let raw = tables[index],
            let table = JPEGHuffmanTable(bits: raw.bits, values: raw.values, isDC: isDC)
        else { throw JPEGFault.broken }
        return table
    }

    private func startSequentialPass() throws {
        for ci in scanComponents {
            dcDerived[components[ci].dcTable & 3] = try derive(dcHuffman, components[ci].dcTable, isDC: true)
            acDerived[components[ci].acTable & 3] = try derive(acHuffman, components[ci].acTable, isDC: false)
        }
        lastDC.update(repeating: 0, count: 4)
        for blkn in 0..<blocksInMCU {
            let index = mcuMembership[blkn]
            let component = components[scanComponents[index]]
            mcuBlocks[blkn] = JPEGMCUBlock(
                dc: dcDerived[component.dcTable]!.pointers, ac: acDerived[component.acTable]!.pointers,
                scanIndex: index, dcNeeded: component.needed, acNeeded: component.needed && component.scaledSize > 1)
        }
        bit.pointee.bitsLeft = 0
        bit.pointee.buffer = 0
        bit.pointee.insufficientData = false
        restartsToGo = restartInterval
    }

    private func startProgressivePass() throws {
        let isDCBand = ss == 0
        var bad = false
        if isDCBand {
            if se != 0 { bad = true }
        } else {
            if ss > se || se >= 64 { bad = true }
            if scanComponents.count != 1 { bad = true }
        }
        if ah != 0, al != ah - 1 { bad = true }
        if al > 13 { bad = true }
        if bad { throw JPEGFault.broken }

        for ci in scanComponents {
            for k in min(ss, 1)...max(se, 9) {
                previousCoefBits[ci][k] = inputScanNumber > 1 ? coefBits[ci][k] : 0
            }
            for k in ss...se { coefBits[ci][k] = al }
        }
        for ci in scanComponents {
            if isDCBand {
                if ah == 0 {
                    dcDerived[components[ci].dcTable & 3] = try derive(dcHuffman, components[ci].dcTable, isDC: true)
                }
            } else {
                acDerived[components[ci].acTable & 3] = try derive(acHuffman, components[ci].acTable, isDC: false)
            }
        }
        // Tables a scan does not read stay as whatever an earlier scan left; they are
        // never consulted.
        for blkn in 0..<blocksInMCU {
            let index = mcuMembership[blkn]
            let component = components[scanComponents[index]]
            let dc = dcDerived[component.dcTable & 3] ?? acDerived[component.acTable & 3]
            let ac = acDerived[component.acTable & 3] ?? dcDerived[component.dcTable & 3]
            guard let dc, let ac else { continue }
            mcuBlocks[blkn] = JPEGMCUBlock(
                dc: dc.pointers, ac: ac.pointers, scanIndex: index, dcNeeded: true, acNeeded: true)
        }
        lastDC.update(repeating: 0, count: 4)
        bit.pointee.bitsLeft = 0
        bit.pointee.buffer = 0
        bit.pointee.insufficientData = false
        eobRun = 0
        restartsToGo = restartInterval
    }

    /// Step over a restart marker and reset the predictors (`process_restart`).
    private func processRestart() -> Bool {
        bit.pointee.bitsLeft = 0
        if !readRestartMarker() { return false }
        lastDC.update(repeating: 0, count: 4)
        eobRun = 0
        restartsToGo = restartInterval
        if bit.pointee.unreadMarker == 0 { bit.pointee.insufficientData = false }
        return true
    }

    /// One MCU into `blockPointers`. False means more input is needed.
    private func decodeMCU() throws -> Bool {
        if progressive { return try decodeProgressiveMCU() }
        var fast = true
        if restartInterval != 0 {
            if restartsToGo == 0, !processRestart() { return false }
            fast = false
        }
        if bit.pointee.limit - bit.pointee.pos < 512 * blocksInMCU || bit.pointee.unreadMarker != 0 {
            fast = false
        }
        if !bit.pointee.insufficientData {
            if !fast
                || !JPEGSequential.decodeUnchecked(bit, mcuBlocks, blocksInMCU, lastDC, blockPointers, natural)
            {
                if !JPEGSequential.decodeChecked(bit, mcuBlocks, blocksInMCU, lastDC, blockPointers, natural) {
                    return false
                }
            }
        }
        if restartInterval != 0 { restartsToGo -= 1 }
        return true
    }

    private func decodeProgressiveMCU() throws -> Bool {
        if restartInterval != 0, restartsToGo == 0, !processRestart() { return false }
        let isDCBand = ss == 0
        if ah == 0 {
            if isDCBand {
                if !bit.pointee.insufficientData, try !decodeDCFirst() { return false }
            } else {
                if !bit.pointee.insufficientData, !decodeACFirst() { return false }
            }
        } else if isDCBand {
            if !decodeDCRefine() { return false }
        } else {
            if !bit.pointee.insufficientData, !decodeACRefine() { return false }
        }
        if restartInterval != 0 { restartsToGo -= 1 }
        return true
    }

    private func decodeDCFirst() throws -> Bool {
        var reader = JPEGBitReader(bit)
        let dc = dcScratch
        dc.update(from: lastDC, count: 4)
        for blkn in 0..<blocksInMCU {
            let index = mcuBlocks[blkn].scanIndex
            let table = mcuBlocks[blkn].dc
            var s = reader.decode(table)
            if s < 0 { return false }
            if s != 0 {
                if !reader.need(s) { return false }
                let r = reader.get(s)
                s = jpegExtend(r, s)
            }
            let (sum, overflow) = dc[index].addingReportingOverflow(Int32(s))
            if overflow { throw JPEGFault.broken }
            dc[index] = sum
            blockPointers[blkn][0] = Int16(truncatingIfNeeded: sum << Int32(al))
        }
        reader.commit()
        lastDC.update(from: dc, count: 4)
        return true
    }

    private func decodeACFirst() -> Bool {
        var run = eobRun
        if run > 0 {
            run -= 1
        } else {
            var reader = JPEGBitReader(bit)
            let block = blockPointers[0]
            let table = mcuBlocks[0].ac
            var k = ss
            while k <= se {
                var s = reader.decode(table)
                if s < 0 { return false }
                var r = s >> 4
                s &= 15
                if s != 0 {
                    k += r
                    if !reader.need(s) { return false }
                    r = reader.get(s)
                    s = jpegExtend(r, s)
                    block[natural[k]] = Int16(truncatingIfNeeded: s << al)
                } else if r == 15 {
                    k += 15
                } else {
                    run = 1 << UInt32(r)
                    if r != 0 {
                        if !reader.need(r) { return false }
                        run += UInt32(reader.get(r))
                    }
                    run -= 1
                    break
                }
                k += 1
            }
            reader.commit()
        }
        eobRun = run
        return true
    }

    private func decodeDCRefine() -> Bool {
        var reader = JPEGBitReader(bit)
        let p1 = Int16(truncatingIfNeeded: 1 << al)
        for blkn in 0..<blocksInMCU {
            if !reader.need(1) { return false }
            if reader.get(1) != 0 { blockPointers[blkn][0] |= p1 }
        }
        reader.commit()
        return true
    }

    private func decodeACRefine() -> Bool {
        var reader = JPEGBitReader(bit)
        let p1 = 1 << al
        let m1 = -1 << al
        var run = eobRun
        let block = blockPointers[0]
        let table = mcuBlocks[0].ac
        let newPositions = self.newPositions
        var newCount = 0
        var k = ss

        // Correction bit for a coefficient that is already nonzero.
        @inline(__always)
        func refine(_ position: Int, _ reader: inout JPEGBitReader) -> Bool {
            if !reader.need(1) { return false }
            if reader.get(1) != 0 {
                let value = Int(block[position])
                if value & p1 == 0 {
                    block[position] = Int16(truncatingIfNeeded: value >= 0 ? value + p1 : value + m1)
                }
            }
            return true
        }

        func undo() -> Bool {
            while newCount > 0 {
                newCount -= 1
                block[newPositions[newCount]] = 0
            }
            return false
        }

        if run == 0 {
            while k <= se {
                var s = reader.decode(table)
                if s < 0 { return undo() }
                var r = s >> 4
                s &= 15
                if s != 0 {
                    if !reader.need(1) { return undo() }
                    s = reader.get(1) != 0 ? p1 : m1
                } else if r != 15 {
                    run = 1 << UInt32(r)
                    if r != 0 {
                        if !reader.need(r) { return undo() }
                        run += UInt32(reader.get(r))
                    }
                    break
                }
                // Pass over already-nonzero coefficients and `r` zero ones.
                repeat {
                    let position = natural[k]
                    if block[position] != 0 {
                        if !refine(position, &reader) { return undo() }
                    } else {
                        r -= 1
                        if r < 0 { break }
                    }
                    k += 1
                } while k <= se
                if s != 0 {
                    let position = natural[k]
                    block[position] = Int16(truncatingIfNeeded: s)
                    newPositions[newCount] = position
                    newCount += 1
                }
                k += 1
            }
        }
        if run > 0 {
            while k <= se {
                let position = natural[k]
                if block[position] != 0, !refine(position, &reader) { return undo() }
                k += 1
            }
            run -= 1
        }
        reader.commit()
        eobRun = run
        return true
    }

    // MARK: Driving the input

    /// Called after each decoded MCU of a single-scan file, with the scan position.
    typealias MCUSink = (_ iMCURow: Int, _ yOffset: Int, _ mcuColumn: Int, _ blocks: UnsafeMutablePointer<Int16>, _ empty: Bool) -> Void

    /// Decode everything the output needs. A single-scan file is decoded straight into
    /// `sink`; anything else is gathered into the coefficient arrays up to the end marker.
    func decodeScans(_ sink: MCUSink?) throws {
        if !fullBuffer {
            try decodeScan(sink)
            return
        }
        while true {
            try decodeScan(nil)
            var stop = MarkerStop.suspended
            while stop == .suspended {
                stop = try readMarkers()
                if stop == .suspended { try suspend() }
            }
            if stop == .eoi {
                eoiReached = true
                return
            }
            if !hasMultipleScans { throw JPEGFault.broken }
            try startInputPass()
        }
    }

    private struct ScanPart {
        var base: UnsafeMutablePointer<Int16>
        var blocksPerRow: Int
        var mcuWidth: Int
        var mcuHeight: Int
        var v: Int
    }

    private func decodeScan(_ sink: MCUSink?) throws {
        let interleaved = scanComponents.count > 1
        let first = components[scanComponents[0]]
        let blockCount = blocksInMCU
        let columns = mcusPerRow
        let rows = totalIMCURows
        let pointers = blockPointers
        if fullBuffer {
            let parts = scanComponents.map { ci -> ScanPart in
                let component = components[ci]
                return ScanPart(
                    base: component.coefficients!, blocksPerRow: component.blocksPerRow,
                    mcuWidth: component.mcuWidth, mcuHeight: component.mcuHeight, v: component.v)
            }
            for iMCURow in 0..<rows {
                let mcuRows = interleaved ? 1 : (iMCURow < rows - 1 ? first.v : first.lastRowHeight)
                for yOffset in 0..<mcuRows {
                    for mcuColumn in 0..<columns {
                        var blkn = 0
                        for part in parts {
                            let startColumn = mcuColumn * part.mcuWidth
                            for yIndex in 0..<part.mcuHeight {
                                let row = iMCURow * part.v + yIndex + yOffset
                                let rowBase = part.base + (row * part.blocksPerRow + startColumn) * 64
                                for xIndex in 0..<part.mcuWidth {
                                    pointers[blkn] = rowBase + xIndex * 64
                                    blkn += 1
                                }
                            }
                        }
                        if !bit.pointee.insufficientData { lastGoodIMCURow = iMCURow }
                        while try !decodeMCU() { try suspend() }
                    }
                }
            }
            return
        }
        let buffer = mcuBuffer
        for i in 0..<blockCount { pointers[i] = buffer + i * 64 }
        let restarts = restartInterval != 0
        for iMCURow in 0..<rows {
            let mcuRows = interleaved ? 1 : (iMCURow < rows - 1 ? first.v : first.lastRowHeight)
            for yOffset in 0..<mcuRows {
                for mcuColumn in 0..<columns {
                    // Once a scan has run dry with no restarts ahead, every later MCU
                    // stays zero; there is nothing to clear or transform.
                    let empty = !restarts && bit.pointee.insufficientData
                    if !empty {
                        buffer.update(repeating: 0, count: blockCount * 64)
                        while try !decodeMCU() { try suspend() }
                    }
                    sink?(iMCURow, yOffset, mcuColumn, buffer, empty)
                }
            }
        }
    }

    /// Markers after the last row of a single-scan file (`jpeg_finish_decompress`).
    /// Running out of input here is not an error; a bad marker still is.
    func finish() throws {
        if eoiReached { return }
        while true {
            let stop = try readMarkers()
            switch stop {
            case .suspended:
                return
            case .eoi:
                eoiReached = true
                return
            case .sos:
                throw JPEGFault.broken
            }
        }
    }

    /// Scan geometry the output stage needs for a single-scan file.
    var scanLayout: (components: [Int], interleaved: Bool) {
        (scanComponents, scanComponents.count > 1)
    }

    var lastIMCURow: Int { totalIMCURows - 1 }
}
