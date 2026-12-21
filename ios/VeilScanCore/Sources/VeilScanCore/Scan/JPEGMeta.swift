/// JPEG container facts read from the marker segments. Port of `veilscan.jpeg_meta`.
public struct JPEGInfo: Equatable, Sendable {
    public var container = false
    public var qualityEst: Int?
    public var subsampling: String?
    public var components: Int?
    public var progressive = false
    public var lumaQ34: Int?
    public var lumaQ43: Int?

    public init() {}
}

public enum JPEGMeta {
    /// Independent JPEG Group standard luminance table, raster 8x8.
    static let standardLuma: [Int] = [
        16, 11, 10, 16, 24, 40, 51, 61,
        12, 12, 14, 19, 26, 58, 60, 55,
        14, 13, 16, 24, 40, 57, 69, 56,
        14, 17, 22, 29, 51, 87, 80, 62,
        18, 22, 37, 56, 68, 109, 103, 77,
        24, 35, 55, 64, 81, 104, 113, 92,
        49, 64, 78, 87, 103, 121, 120, 101,
        72, 92, 95, 98, 112, 100, 103, 99,
    ]

    /// Raster indices in zigzag visit order (DQT payload order).
    static let zigzag: [Int] = [
        0, 1, 8, 16, 9, 2, 3, 10,
        17, 24, 32, 25, 18, 11, 4, 5,
        12, 19, 26, 33, 40, 48, 41, 34,
        27, 20, 13, 6, 7, 14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36,
        29, 22, 15, 23, 30, 37, 44, 51,
        58, 59, 52, 45, 38, 31, 39, 46,
        53, 60, 61, 54, 47, 55, 62, 63,
    ]

    public static func isJPEG(_ data: [UInt8]?) -> Bool {
        guard let data, data.count >= 3 else { return false }
        return data[0] == 0xFF && data[1] == 0xD8
    }

    /// Parse SOI / DQT / SOF. Never fails on garbage.
    public static func inspect(_ data: [UInt8]?) -> JPEGInfo {
        var out = JPEGInfo()
        guard let raw = data, isJPEG(raw) else { return out }
        out.container = true
        var qtables: [Int: [Int]] = [:]
        var i = 2
        let n = raw.count
        while i < n - 1 {
            if raw[i] != 0xFF {
                i += 1
                continue
            }
            while i < n && raw[i] == 0xFF { i += 1 }
            if i >= n { break }
            let marker = raw[i]
            i += 1
            if marker == 0xD8 || marker == 0xD9 { continue }
            if marker >= 0xD0 && marker <= 0xD7 { continue }
            if marker == 0xDA { break }
            if i + 2 > n { break }
            let seglen = Int(raw[i]) << 8 | Int(raw[i + 1])
            if seglen < 2 { break }
            let lo = min(i + 2, n)
            let hi = min(i + seglen, n)
            let payload = Array(raw[lo..<max(lo, hi)])
            i += seglen
            if marker == 0xDB {
                readDQT(payload, &qtables)
            } else if marker >= 0xC0 && marker <= 0xC3 {
                out.progressive = marker == 0xC2
                let (comps, sub) = readSOF(payload)
                out.components = comps
                out.subsampling = sub
            }
        }
        var luma: [Int]?
        if let t = qtables[0], !t.isEmpty {
            luma = t
        } else if let first = qtables.keys.min() {
            luma = qtables[first]
        }
        if let luma, luma.count == 64 {
            out.qualityEst = qualityFromLuma(luma)
            out.lumaQ34 = lumaStep(luma, 3, 4)
            out.lumaQ43 = lumaStep(luma, 4, 3)
        }
        return out
    }

    /// Luma DQT step at raster (u, v). The payload is in zigzag order.
    static func lumaStep(_ lumaZZ: [Int], _ u: Int, _ v: Int) -> Int? {
        let raster = u * 8 + v
        guard let zz = zigzag.firstIndex(of: raster), zz < lumaZZ.count else { return nil }
        return lumaZZ[zz]
    }

    static func readDQT(_ payload: [UInt8], _ dest: inout [Int: [Int]]) {
        var k = 0
        while k + 1 <= payload.count {
            let info = payload[k]
            k += 1
            let precision = info >> 4
            let tableID = Int(info & 0x0F)
            let step = precision != 0 ? 2 : 1
            let need = 64 * step
            if k + need > payload.count { return }
            var table = [Int](repeating: 0, count: 64)
            if step == 1 {
                for j in 0..<64 { table[j] = Int(payload[k + j]) }
            } else {
                for j in 0..<64 { table[j] = Int(payload[k + 2 * j]) << 8 | Int(payload[k + 2 * j + 1]) }
            }
            k += need
            dest[tableID] = table
        }
    }

    static func readSOF(_ payload: [UInt8]) -> (Int?, String?) {
        if payload.count < 6 { return (nil, nil) }
        let ncomp = Int(payload[5])
        if ncomp < 1 || payload.count < 6 + 3 * ncomp { return (ncomp, nil) }
        var samp: [(Int, Int)] = []
        for c in 0..<ncomp {
            let byte = payload[6 + 3 * c + 1]
            samp.append((Int(byte >> 4), Int(byte & 0x0F)))
        }
        let (yh, yv) = samp[0]
        if ncomp == 1 { return (ncomp, "4:4:4") }
        let (cbh, cbv) = samp[1]
        let label: String
        if yh == 1 && yv == 1 && cbh == 1 && cbv == 1 {
            label = "4:4:4"
        } else if yh == 2 && yv == 1 && cbh == 1 && cbv == 1 {
            label = "4:2:2"
        } else if yh == 2 && yv == 2 && cbh == 1 && cbv == 1 {
            label = "4:2:0"
        } else {
            label = "\(yh)x\(yv):\(cbh)x\(cbv)"
        }
        return (ncomp, label)
    }

    static func qualityFromLuma(_ dqtZZ: [Int]) -> Int {
        var scales: [Double] = []
        for (q, idx) in zip(dqtZZ, zigzag) {
            let s = standardLuma[idx]
            if s <= 0 { continue }
            scales.append(Double(max(q, 1)) / Double(s))
        }
        if scales.isEmpty { return 50 }
        scales.sort()
        let mid = scales[scales.count / 2]
        let est: Double
        if mid <= 0.02 {
            est = 100
        } else if mid <= 1.0 {
            est = 100.0 - 50.0 * mid
        } else {
            est = 50.0 / mid
        }
        // Python round(): ties go to the even integer.
        return Int(max(1, min(100, est.rounded(.toNearestOrEven))))
    }

    /// Blend weight toward the frequency specialist. 0 when the image is not JPEG-like;
    /// heavier at low quality.
    public static func freqWeight(_ qualityEst: Int?, jpegLike: Bool, blockiness: Double = 0.0) -> Double {
        if !jpegLike { return 0.0 }
        if let q = qualityEst {
            if q <= 50 { return 0.70 }
            if q >= 90 { return 0.25 }
            let t = Double(q - 50) / 40.0
            return PyFormat.round(0.70 - t * 0.45, 4)
        }
        if blockiness >= 1.20 { return 0.70 }
        if blockiness >= 1.10 { return 0.50 }
        return 0.25
    }
}
