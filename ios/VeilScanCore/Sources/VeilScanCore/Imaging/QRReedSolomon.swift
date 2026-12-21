/// Reed-Solomon error correction over GF(256) with the QR code field polynomial
/// x^8 + x^4 + x^3 + x^2 + 1 and generator roots alpha^0 ... alpha^(n - 1).
enum QRReedSolomon {
    /// exp[i] = alpha^i for i in 0..<510, so a sum of two logarithms needs no reduction.
    static let exp: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 510)
        var x = 1
        for i in 0..<255 {
            table[i] = UInt8(x)
            table[i + 255] = UInt8(x)
            x <<= 1
            if x & 0x100 != 0 { x ^= 0x11D }
        }
        return table
    }()

    static let log: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256)
        for i in 0..<255 { table[Int(exp[i])] = UInt8(i) }
        return table
    }()

    /// Correct `block` (data codewords followed by `eccCount` error-correction codewords) in place.
    ///
    /// Returns the number of codewords corrected, or nil when the block holds more errors
    /// than `eccCount / 2`. A corrected block is checked again: its syndromes must all be zero.
    static func correct(_ block: inout [UInt8], eccCount: Int) -> Int? {
        let n = block.count
        guard eccCount >= 2, n > eccCount, n <= 255 else { return nil }
        return exp.withUnsafeBufferPointer { ex -> Int? in
            log.withUnsafeBufferPointer { lg -> Int? in
                @inline(__always) func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
                    a == 0 || b == 0 ? 0 : ex[Int(lg[Int(a)]) + Int(lg[Int(b)])]
                }
                @inline(__always) func div(_ a: UInt8, _ b: UInt8) -> UInt8 {
                    a == 0 ? 0 : ex[Int(lg[Int(a)]) + 255 - Int(lg[Int(b)])]
                }
                func syndromes(_ codewords: [UInt8]) -> ([UInt8], Bool) {
                    var out = [UInt8](repeating: 0, count: eccCount)
                    var any = false
                    for j in 0..<eccCount {
                        var s: UInt8 = 0
                        for c in codewords {
                            s = (s == 0 ? 0 : ex[Int(lg[Int(s)]) + j]) ^ c
                        }
                        out[j] = s
                        if s != 0 { any = true }
                    }
                    return (out, any)
                }

                let (synd, hasError) = syndromes(block)
                if !hasError { return 0 }

                // Berlekamp-Massey: shortest recurrence that produces the syndromes.
                var sigma = [UInt8](repeating: 0, count: eccCount + 1)
                var previous = sigma
                sigma[0] = 1
                previous[0] = 1
                var errors = 0
                var shift = 1
                var lastDiscrepancy: UInt8 = 1
                for i in 0..<eccCount {
                    var d = synd[i]
                    if errors > 0 {
                        for j in 1...errors { d ^= mul(sigma[j], synd[i - j]) }
                    }
                    if d == 0 {
                        shift += 1
                        continue
                    }
                    let scale = div(d, lastDiscrepancy)
                    let saved = sigma
                    var j = 0
                    while j + shift <= eccCount {
                        sigma[j + shift] ^= mul(scale, previous[j])
                        j += 1
                    }
                    if 2 * errors <= i {
                        errors = i + 1 - errors
                        previous = saved
                        lastDiscrepancy = d
                        shift = 1
                    } else {
                        shift += 1
                    }
                }
                if errors == 0 || errors > eccCount / 2 { return nil }

                // Chien search. A root at alpha^(-p) marks an error at power p,
                // which is codeword index n - 1 - p.
                var powers = [Int]()
                powers.reserveCapacity(errors)
                for p in 0..<n {
                    let inverse = (255 - p) % 255
                    var value: UInt8 = 0
                    var j = errors
                    while j >= 0 {
                        value = (value == 0 ? 0 : ex[Int(lg[Int(value)]) + inverse]) ^ sigma[j]
                        j -= 1
                    }
                    if value == 0 {
                        powers.append(p)
                        if powers.count > errors { return nil }
                    }
                }
                if powers.count != errors { return nil }

                // Forney: omega = S * sigma mod x^errors; with first root alpha^0 the error
                // value is X * omega(1/X) / sigma'(1/X).
                var omega = [UInt8](repeating: 0, count: errors)
                for k in 0..<errors {
                    var v: UInt8 = 0
                    for j in 0...k { v ^= mul(sigma[j], synd[k - j]) }
                    omega[k] = v
                }
                var corrected = block
                for p in powers {
                    let inverse = (255 - p) % 255
                    var numerator: UInt8 = 0
                    var k = errors - 1
                    while k >= 0 {
                        numerator = (numerator == 0 ? 0 : ex[Int(lg[Int(numerator)]) + inverse]) ^ omega[k]
                        k -= 1
                    }
                    // Formal derivative keeps the odd-degree terms.
                    var denominator: UInt8 = 0
                    var j = 1
                    while j <= errors {
                        let c = sigma[j]
                        if c != 0 {
                            denominator ^= ex[(Int(lg[Int(c)]) + inverse * (j - 1)) % 255]
                        }
                        j += 2
                    }
                    if denominator == 0 { return nil }
                    let magnitude = mul(ex[p], div(numerator, denominator))
                    if magnitude == 0 { return nil }
                    corrected[n - 1 - p] ^= magnitude
                }
                if syndromes(corrected).1 { return nil }
                block = corrected
                return errors
            }
        }
    }
}
