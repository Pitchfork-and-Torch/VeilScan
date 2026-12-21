/// CRC-32 (IEEE 802.3), as used by PNG, gzip, and zip.
public enum CRC32 {
    static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for n in 0..<256 {
            var c = UInt32(n)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1
            }
            t[n] = c
        }
        return t
    }()

    /// Python `zlib.crc32(data, seed)`.
    public static func checksum(_ data: [UInt8], seed: UInt32 = 0) -> UInt32 {
        data.withUnsafeBufferPointer { checksum($0, seed: seed) }
    }

    public static func checksum(_ data: ArraySlice<UInt8>, seed: UInt32 = 0) -> UInt32 {
        data.withUnsafeBufferPointer { checksum($0, seed: seed) }
    }

    public static func checksum(_ data: UnsafeBufferPointer<UInt8>, seed: UInt32 = 0) -> UInt32 {
        var c = seed ^ 0xFFFF_FFFF
        table.withUnsafeBufferPointer { t in
            for b in data {
                c = t[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8)
            }
        }
        return c ^ 0xFFFF_FFFF
    }
}

/// Adler-32, the zlib stream trailer.
public enum Adler32 {
    public static func checksum(_ data: [UInt8], seed: UInt32 = 1) -> UInt32 {
        data.withUnsafeBufferPointer { checksum($0, seed: seed) }
    }

    public static func checksum(_ data: UnsafeBufferPointer<UInt8>, seed: UInt32 = 1) -> UInt32 {
        var a = seed & 0xFFFF
        var b = (seed >> 16) & 0xFFFF
        var i = 0
        let n = data.count
        while i < n {
            // 5552 is the largest block that cannot overflow 32 bits before the modulo.
            let end = min(n, i + 5552)
            while i < end {
                a &+= UInt32(data[i])
                b &+= a
                i += 1
            }
            a %= 65521
            b %= 65521
        }
        return (b << 16) | a
    }
}

/// SHA-256 (FIPS 180-4). Streaming, so a large file is never held twice.
public struct SHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    private var h: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]
    private var pending: [UInt8] = []
    private var length: UInt64 = 0

    public init() {
        pending.reserveCapacity(64)
    }

    public mutating func update(_ data: [UInt8]) {
        data.withUnsafeBufferPointer { update($0) }
    }

    public mutating func update(_ data: UnsafeBufferPointer<UInt8>) {
        length &+= UInt64(data.count)
        var i = 0
        let n = data.count
        if !pending.isEmpty {
            while i < n && pending.count < 64 {
                pending.append(data[i])
                i += 1
            }
            if pending.count == 64 {
                pending.withUnsafeBufferPointer { compress($0.baseAddress!) }
                pending.removeAll(keepingCapacity: true)
            }
        }
        if let base = data.baseAddress {
            while n - i >= 64 {
                compress(base + i)
                i += 64
            }
        }
        while i < n {
            pending.append(data[i])
            i += 1
        }
    }

    private mutating func compress(_ p: UnsafePointer<UInt8>) {
        var w = [UInt32](repeating: 0, count: 64)
        for t in 0..<16 {
            let j = t * 4
            w[t] = (UInt32(p[j]) << 24) | (UInt32(p[j + 1]) << 16) | (UInt32(p[j + 2]) << 8) | UInt32(p[j + 3])
        }
        for t in 16..<64 {
            let x = w[t - 15]
            let y = w[t - 2]
            let s0 = ((x >> 7) | (x << 25)) ^ ((x >> 18) | (x << 14)) ^ (x >> 3)
            let s1 = ((y >> 17) | (y << 15)) ^ ((y >> 19) | (y << 13)) ^ (y >> 10)
            w[t] = w[t - 16] &+ s0 &+ w[t - 7] &+ s1
        }
        var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
        for t in 0..<64 {
            let s1 = ((e >> 6) | (e << 26)) ^ ((e >> 11) | (e << 21)) ^ ((e >> 25) | (e << 7))
            let ch = (e & f) ^ (~e & g)
            let t1 = hh &+ s1 &+ ch &+ SHA256.k[t] &+ w[t]
            let s0 = ((a >> 2) | (a << 30)) ^ ((a >> 13) | (a << 19)) ^ ((a >> 22) | (a << 10))
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let t2 = s0 &+ maj
            hh = g
            g = f
            f = e
            e = d &+ t1
            d = c
            c = b
            b = a
            a = t1 &+ t2
        }
        h[0] &+= a
        h[1] &+= b
        h[2] &+= c
        h[3] &+= d
        h[4] &+= e
        h[5] &+= f
        h[6] &+= g
        h[7] &+= hh
    }

    public mutating func finalize() -> [UInt8] {
        let bits = length &* 8
        var tail = pending
        tail.append(0x80)
        while tail.count % 64 != 56 { tail.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            tail.append(UInt8((bits >> UInt64(shift)) & 0xFF))
        }
        tail.withUnsafeBufferPointer { buf in
            var i = 0
            while i < buf.count {
                compress(buf.baseAddress! + i)
                i += 64
            }
        }
        var out = [UInt8]()
        out.reserveCapacity(32)
        for v in h {
            out.append(UInt8(v >> 24))
            out.append(UInt8((v >> 16) & 0xFF))
            out.append(UInt8((v >> 8) & 0xFF))
            out.append(UInt8(v & 0xFF))
        }
        return out
    }

    /// Python `hashlib.sha256(data).hexdigest()`.
    public static func hex(_ data: [UInt8]) -> String {
        var s = SHA256()
        s.update(data)
        return s.finalize().hexString()
    }
}
