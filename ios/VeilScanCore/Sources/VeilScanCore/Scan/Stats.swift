import Foundation

/// NumPy-compatible reductions, order statistics and binning on float64 data.
///
/// Results feed thresholds, so the summation order follows NumPy where NumPy defines one.
public enum NP {
    /// `np.sum` of a contiguous float64 run: pairwise summation in blocks of 128
    /// with eight running accumulators.
    public static func sum(_ p: UnsafeBufferPointer<Double>) -> Double {
        guard let base = p.baseAddress, p.count > 0 else { return 0.0 }
        // The reduction starts from the additive identity, so a sum of negative zeros is +0.
        return 0.0 + pairwise(base, p.count)
    }

    public static func sum(_ a: [Double]) -> Double {
        a.withUnsafeBufferPointer { sum($0) }
    }

    public static func sum(_ a: ArraySlice<Double>) -> Double {
        a.withUnsafeBufferPointer { sum($0) }
    }

    /// `np.sum` of a two-dimensional strided view, given its elements in row-major order.
    ///
    /// `contiguous` says whether the view's rows follow each other at the column stride,
    /// in which case NumPy reduces it as one run. Otherwise it is reduced through a
    /// buffer of 8192 elements holding whole rows, or row by row when a row is longer.
    public static func sumView(_ flat: [Double], rows: Int, cols: Int, contiguous: Bool) -> Double {
        let n = rows * cols
        if contiguous || n <= 8192 || rows <= 1 { return sum(flat) }
        let chunk = cols > 8192 ? cols : (8192 / cols) * cols
        return flat.withUnsafeBufferPointer { p -> Double in
            guard let base = p.baseAddress else { return 0.0 }
            var acc = 0.0
            var start = 0
            while start < n {
                let count = Swift.min(chunk, n - start)
                acc += pairwise(base + start, count)
                start += count
            }
            return acc
        }
    }

    static func pairwise(_ a: UnsafePointer<Double>, _ n: Int) -> Double {
        if n < 8 {
            var res = -0.0
            for i in 0..<n { res += a[i] }
            return res
        }
        if n <= 128 {
            var r0 = a[0], r1 = a[1], r2 = a[2], r3 = a[3]
            var r4 = a[4], r5 = a[5], r6 = a[6], r7 = a[7]
            let whole = n - (n % 8)
            var i = 8
            while i < whole {
                r0 += a[i]
                r1 += a[i + 1]
                r2 += a[i + 2]
                r3 += a[i + 3]
                r4 += a[i + 4]
                r5 += a[i + 5]
                r6 += a[i + 6]
                r7 += a[i + 7]
                i += 8
            }
            var res = ((r0 + r1) + (r2 + r3)) + ((r4 + r5) + (r6 + r7))
            while i < n {
                res += a[i]
                i += 1
            }
            return res
        }
        var n2 = n / 2
        n2 -= n2 % 8
        return pairwise(a, n2) + pairwise(a + n2, n - n2)
    }

    /// `np.mean`. An empty input gives NaN, as NumPy does.
    public static func mean(_ a: [Double]) -> Double {
        sum(a) / Double(a.count)
    }

    public static func mean(_ p: UnsafeBufferPointer<Double>) -> Double {
        sum(p) / Double(p.count)
    }

    /// Mean of the squares, `np.mean(a ** 2)`.
    public static func meanSquare(_ a: [Double]) -> Double {
        var sq = [Double](repeating: 0, count: a.count)
        for i in 0..<a.count { sq[i] = a[i] * a[i] }
        return mean(sq)
    }

    /// `np.var` (population variance).
    public static func variance(_ a: [Double]) -> Double {
        let m = mean(a)
        var sq = [Double](repeating: 0, count: a.count)
        for i in 0..<a.count {
            let d = a[i] - m
            sq[i] = d * d
        }
        return mean(sq)
    }

    /// `np.std` (population standard deviation).
    public static func std(_ a: [Double]) -> Double {
        variance(a).squareRoot()
    }

    /// `np.rint`: round half to even.
    @inlinable
    public static func rint(_ x: Double) -> Double {
        x.rounded(.toNearestOrEven)
    }

    /// `np.clip` for one value. NaN passes through.
    @inlinable
    public static func clip(_ x: Double, _ lo: Double, _ hi: Double) -> Double {
        if x.isNaN { return x }
        return x < lo ? lo : (x > hi ? hi : x)
    }

    /// `np.max` of a list: NaN if any element is NaN.
    public static func max(_ a: [Double]) -> Double {
        var m = -Double.infinity
        for v in a {
            if v.isNaN { return v }
            if v > m { m = v }
        }
        return m
    }

    // MARK: Order statistics

    /// Rearranges `a` so that `a[k]` holds the value a full sort would put there, with
    /// nothing larger before it and nothing smaller after it.
    static func selectNth(_ a: inout [Double], _ k: Int) {
        a.withUnsafeMutableBufferPointer { buf in
            var lo = 0
            var hi = buf.count - 1
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                // Median of three as the pivot.
                if buf[mid] < buf[lo] { buf.swapAt(mid, lo) }
                if buf[hi] < buf[lo] { buf.swapAt(hi, lo) }
                if buf[hi] < buf[mid] { buf.swapAt(hi, mid) }
                let pivot = buf[mid]
                var i = lo
                var j = hi
                while i <= j {
                    while buf[i] < pivot { i += 1 }
                    while buf[j] > pivot { j -= 1 }
                    if i <= j {
                        buf.swapAt(i, j)
                        i += 1
                        j -= 1
                    }
                }
                if k <= j {
                    hi = j
                } else if k >= i {
                    lo = i
                } else {
                    return
                }
            }
        }
    }

    /// `np.percentile(a, q)` with the default linear method. `q` is in percent.
    public static func percentile(_ a: [Double], _ q: Double) -> Double {
        let n = a.count
        if n == 0 { return .nan }
        for v in a where v.isNaN { return .nan }
        let quantile = q / 100.0
        let virtual = Double(n - 1) * quantile
        var work = a
        if virtual >= Double(n - 1) {
            var m = work[0]
            for v in work where v > m { m = v }
            return m
        }
        if virtual < 0 {
            var m = work[0]
            for v in work where v < m { m = v }
            return m
        }
        let prev = Int(virtual.rounded(.down))
        selectNth(&work, prev)
        let lower = work[prev]
        var upper = work[prev + 1]
        for i in (prev + 1)..<n where work[i] < upper { upper = work[i] }
        let gamma = virtual - Double(prev)
        let diff = upper - lower
        if gamma >= 0.5 {
            return upper - diff * (1.0 - gamma)
        }
        return lower + diff * gamma
    }

    /// `np.percentile` for values that are small non-negative integers, given as counts per value.
    public static func percentile(counts: [Int], _ q: Double) -> Double {
        var n = 0
        for c in counts { n += c }
        if n == 0 { return .nan }
        let quantile = q / 100.0
        let virtual = Double(n - 1) * quantile
        func value(at index: Int) -> Double {
            var seen = 0
            for (v, c) in counts.enumerated() {
                seen += c
                if index < seen { return Double(v) }
            }
            return Double(counts.count - 1)
        }
        if virtual >= Double(n - 1) { return value(at: n - 1) }
        if virtual < 0 { return value(at: 0) }
        let prev = Int(virtual.rounded(.down))
        let lower = value(at: prev)
        let upper = value(at: prev + 1)
        let gamma = virtual - Double(prev)
        let diff = upper - lower
        if gamma >= 0.5 {
            return upper - diff * (1.0 - gamma)
        }
        return lower + diff * gamma
    }

    /// `np.median`. NaN if any element is NaN.
    public static func median(_ a: [Double]) -> Double {
        let n = a.count
        if n == 0 { return .nan }
        for v in a where v.isNaN { return .nan }
        var work = a
        let half = n / 2
        selectNth(&work, half)
        if n % 2 == 1 { return work[half] }
        var below = work[0]
        for i in 0..<half where work[i] > below { below = work[i] }
        return (below + work[half]) / 2.0
    }

    // MARK: Histograms

    /// `np.linspace(start, stop, count)` with the endpoint included.
    public static func linspace(_ start: Double, _ stop: Double, _ count: Int) -> [Double] {
        if count <= 0 { return [] }
        if count == 1 { return [start] }
        let div = Double(count - 1)
        let delta = stop - start
        let step = delta / div
        var out = [Double](repeating: 0, count: count)
        if step == 0 {
            for i in 0..<count { out[i] = (Double(i) / div) * delta + start }
        } else {
            for i in 0..<count { out[i] = Double(i) * step + start }
        }
        out[count - 1] = stop
        return out
    }

    /// `np.histogram(a, bins=bins, range=range)` with equal-width bins.
    ///
    /// Without a range the data minimum and maximum are used, widened by 0.5 on each
    /// side when they coincide. Values outside the range are dropped; the last bin
    /// includes its right edge.
    public static func histogram(
        _ a: UnsafeBufferPointer<Double>, bins: Int, range: (Double, Double)? = nil
    ) -> (counts: [Int], edges: [Double]) {
        var first = 0.0
        var last = 1.0
        if let range {
            first = range.0
            last = range.1
        } else if a.count > 0 {
            first = a[0]
            last = a[0]
            for v in a {
                if v < first { first = v }
                if v > last { last = v }
            }
        }
        if first == last {
            first -= 0.5
            last += 0.5
        }
        let edges = linspace(first, last, bins + 1)
        var counts = [Int](repeating: 0, count: bins)
        let denom = last - first
        let scale = Double(bins)
        edges.withUnsafeBufferPointer { e in
            counts.withUnsafeMutableBufferPointer { c in
                for v in a {
                    if !(v >= first && v <= last) { continue }
                    var idx = Int(((v - first) / denom) * scale)
                    if idx == bins { idx -= 1 }
                    // The index can land one bin off within an ulp of an edge.
                    if v < e[idx] {
                        idx -= 1
                    } else if v >= e[idx + 1] && idx != bins - 1 {
                        idx += 1
                    }
                    c[idx] += 1
                }
            }
        }
        return (counts, edges)
    }

    public static func histogram(
        _ a: [Double], bins: Int, range: (Double, Double)? = nil
    ) -> (counts: [Int], edges: [Double]) {
        a.withUnsafeBufferPointer { histogram($0, bins: bins, range: range) }
    }

    /// The `density=True` normalization of `np.histogram`: count / bin width / total count.
    public static func density(counts: [Int], edges: [Double]) -> [Double] {
        var total = 0
        for c in counts { total += c }
        let t = Double(total)
        var out = [Double](repeating: 0, count: counts.count)
        for i in 0..<counts.count {
            out[i] = Double(counts[i]) / (edges[i + 1] - edges[i]) / t
        }
        return out
    }

    /// `-(p * np.log2(p)).sum()` over the positive entries of a histogram.
    public static func entropyOfDensity(_ hist: [Double]) -> Double {
        var terms = [Double]()
        terms.reserveCapacity(hist.count)
        for p in hist where p > 0 { terms.append(p * log2(p)) }
        return -sum(terms)
    }

    /// `np.corrcoef(x, y)[0, 1]`. NumPy takes the three inner products from BLAS, whose
    /// summation order is not specified; plain left-to-right sums are used here.
    public static func corrcoef(_ x: [Double], _ y: [Double]) -> Double {
        let n = Swift.min(x.count, y.count)
        let mx = mean(x)
        let my = mean(y)
        var sxx = 0.0
        var syy = 0.0
        var sxy = 0.0
        for i in 0..<n {
            let dx = x[i] - mx
            let dy = y[i] - my
            sxx += dx * dx
            syy += dy * dy
            sxy += dx * dy
        }
        let norm = 1.0 / Double(n - 1)
        let cxx = sxx * norm
        let cyy = syy * norm
        let cxy = sxy * norm
        let r = cxy / cxx.squareRoot() / cyy.squareRoot()
        return clip(r, -1.0, 1.0)
    }
}

/// Special functions matched to the SciPy routines the detectors call.
public enum Stats {
    /// `scipy.stats.chi2.sf(x, df)`: the upper tail of the chi-square distribution.
    public static func chi2SF(_ x: Double, df: Double) -> Double {
        if x.isNaN || df.isNaN || !(df > 0) { return .nan }
        if x <= 0 { return 1.0 }
        if x.isInfinite { return 0.0 }
        return gammaincc(df / 2.0, x / 2.0)
    }

    private static let machEp = 1.1102230246251565404236316680908203125e-16
    private static let maxLog = 7.097827128933839730962063185871e2
    private static let euler = 0.577215664901532860606512090082402431
    private static let lanczosG = 6.024680040776729583740234375

    /// Regularized upper incomplete gamma function Q(a, x), `scipy.special.gammaincc`.
    ///
    /// Same regions and series as the Cephes-derived routine SciPy uses, so the far
    /// tail agrees to the last few bits, not only to a fixed absolute error.
    public static func gammaincc(_ a: Double, _ x: Double) -> Double {
        if a.isNaN || x.isNaN { return .nan }
        if x < 0 || a < 0 { return .nan }
        if a == 0 { return x > 0 ? 0.0 : .nan }
        if x == 0 { return 1.0 }
        if a.isInfinite { return x.isInfinite ? .nan : 1.0 }
        if x.isInfinite { return 0.0 }

        let ratio = abs(x - a) / a
        if a > 20 && a < 200 && ratio < 0.3 {
            return asymptoticSeries(a, x, upper: true)
        } else if a > 200 && ratio < 4.5 / a.squareRoot() {
            return asymptoticSeries(a, x, upper: true)
        }

        if x > 1.1 {
            if x < a { return 1.0 - igamSeries(a, x) }
            return igamcContinuedFraction(a, x)
        } else if x <= 0.5 {
            if -0.4 / log(x) < a { return 1.0 - igamSeries(a, x) }
            return igamcSeries(a, x)
        } else {
            if x * 1.1 < a { return 1.0 - igamSeries(a, x) }
            return igamcSeries(a, x)
        }
    }

    /// Regularized lower incomplete gamma function P(a, x), `scipy.special.gammainc`.
    public static func gammainc(_ a: Double, _ x: Double) -> Double {
        if a.isNaN || x.isNaN { return .nan }
        if x < 0 || a < 0 { return .nan }
        if a == 0 { return x > 0 ? 1.0 : .nan }
        if x == 0 { return 0.0 }
        if a.isInfinite { return x.isInfinite ? .nan : 0.0 }
        if x.isInfinite { return 1.0 }

        let ratio = abs(x - a) / a
        if a > 20 && a < 200 && ratio < 0.3 {
            return asymptoticSeries(a, x, upper: false)
        } else if a > 200 && ratio < 4.5 / a.squareRoot() {
            return asymptoticSeries(a, x, upper: false)
        }
        if (x > 1.0 && x > a) || a < machEp {
            return 1.0 - gammaincc(a, x)
        }
        return igamSeries(a, x)
    }

    @inline(__always)
    private static func polevl(_ x: Double, _ coef: [Double]) -> Double {
        var ans = coef[0]
        for i in 1..<coef.count { ans = ans * x + coef[i] }
        return ans
    }

    /// Polynomial whose leading coefficient is an implied 1.
    @inline(__always)
    private static func p1evl(_ x: Double, _ coef: [Double]) -> Double {
        var ans = x + coef[0]
        for i in 1..<coef.count { ans = ans * x + coef[i] }
        return ans
    }

    private static let lgamA: [Double] = [
        8.11614167470508450300e-4, -5.95061904284301438324e-4, 7.93650340457716943945e-4,
        -2.77777777730099687205e-3, 8.33333333333331927722e-2,
    ]
    private static let lgamB: [Double] = [
        -1.37825152569120859100e3, -3.88016315134637840924e4, -3.31612992738871184744e5,
        -1.16237097492762307383e6, -1.72173700820839662146e6, -8.53555664245765465627e5,
    ]
    private static let lgamC: [Double] = [
        -3.51815701436523470549e2, -1.70642106651881159223e4, -2.20528590553854454839e5,
        -1.13933444367982507207e6, -2.53252307177582951285e6, -2.01889141433532773231e6,
    ]
    private static let logSqrt2Pi = 0.91893853320467274178

    /// Natural log of |Gamma(x)|, the Cephes `lgam`.
    public static func lgam(_ x0: Double) -> Double {
        var x = x0
        if !x.isFinite { return x }
        if x < -34.0 {
            let q = -x
            let w = lgam(q)
            var p = q.rounded(.down)
            if p == q { return .infinity }
            var z = q - p
            if z > 0.5 {
                p += 1.0
                z = p - q
            }
            z = q * sin(Double.pi * z)
            if z == 0.0 { return .infinity }
            return 1.144729885849400174143427351353058711647 - log(z) - w
        }
        if x != 0.0 && abs(x) < Double.leastNormalMagnitude {
            return -log(abs(x))
        }
        if x < 13.0 {
            var z = 1.0
            var p = 0.0
            var u = x
            while u >= 3.0 {
                p -= 1.0
                u = x + p
                z *= u
            }
            while u < 2.0 {
                if u == 0.0 { return .infinity }
                z /= u
                p += 1.0
                u = x + p
            }
            if z < 0.0 { z = -z }
            if u == 2.0 { return log(z) }
            p -= 2.0
            x = x + p
            p = x * polevl(x, lgamB) / p1evl(x, lgamC)
            return log(z) + p
        }
        if x > 2.556348e305 { return .infinity }
        if x >= 1000.0 {
            let q = (x - 0.5) * log(x) - x + logSqrt2Pi
            if x > 1.0e8 { return q }
            var p = 1.0 / (x * x)
            p = ((7.9365079365079365079365e-4 * p - 2.7777777777777777777778e-3) * p + 0.0833333333333333333333) / x
            return q + p
        }
        let q = (x - 0.5) * log(x) - x + logSqrt2Pi
        let p = 1.0 / (x * x)
        return q + polevl(p, lgamA) / x
    }

    /// Riemann zeta at the integers 2...64.
    private static let zetaTable: [Double] = [
        1.6449340668482264365, 1.2020569031595942854, 1.0823232337111381915, 1.0369277551433699263,
        1.0173430619844491397, 1.0083492773819228268, 1.0040773561979443394, 1.0020083928260822144,
        1.0009945751278180853, 1.0004941886041194646, 1.0002460865533080483, 1.0001227133475784891,
        1.0000612481350587048, 1.0000305882363070205, 1.0000152822594086519, 1.0000076371976378998,
        1.0000038172932649998, 1.0000019082127165539, 1.0000009539620338728, 1.0000004769329867878,
        1.0000002384505027277, 1.0000001192199259653, 1.0000000596081890513, 1.0000000298035035147,
        1.0000000149015548284, 1.0000000074507117898, 1.0000000037253340248, 1.0000000018626597235,
        1.0000000009313274324, 1.0000000004656629065, 1.0000000002328311834, 1.0000000001164155017,
        1.0000000000582077209, 1.0000000000291038504, 1.0000000000145519219, 1.0000000000072759598,
        1.0000000000036379795, 1.0000000000018189897, 1.0000000000009094948, 1.0000000000004547474,
        1.0000000000002273737, 1.0000000000001136868, 1.0000000000000568434, 1.0000000000000284217,
        1.0000000000000142109, 1.0000000000000071054, 1.0000000000000035527, 1.0000000000000017764,
        1.0000000000000008882, 1.0000000000000004441, 1.000000000000000222, 1.000000000000000111,
        1.0000000000000000555, 1.0000000000000000278, 1.0000000000000000139, 1.0000000000000000069,
        1.0000000000000000035, 1.0000000000000000017, 1.0000000000000000009, 1.0000000000000000004,
        1.0000000000000000002, 1.0000000000000000001, 1.0000000000000000001,
    ]

    private static func zetaInt(_ n: Int) -> Double {
        if n - 2 < zetaTable.count { return zetaTable[n - 2] }
        return 1.0 + pow(2.0, -Double(n)) + pow(3.0, -Double(n))
    }

    /// lgam(1 + x) near x = 0 by its Taylor series.
    private static func lgam1pTaylor(_ x: Double) -> Double {
        if x == 0 { return 0 }
        var res = -euler * x
        var xfac = -x
        for n in 2..<500 {
            xfac *= -x
            let coeff = zetaInt(n) * xfac / Double(n)
            res += coeff
            if abs(coeff) <= machEp * abs(res) { break }
        }
        return res
    }

    private static func lgam1p(_ x: Double) -> Double {
        if abs(x) <= 0.5 { return lgam1pTaylor(x) }
        if abs(x - 1) < 0.5 { return log(x) + lgam1pTaylor(x - 1) }
        return lgam(x + 1)
    }

    /// log(1 + x) - x without cancellation for small x.
    private static func log1pmx(_ x: Double) -> Double {
        if abs(x) < 0.5 {
            var xfac = x
            var res = 0.0
            for n in 2..<500 {
                xfac *= -x
                let term = xfac / Double(n)
                res += term
                if abs(term) < machEp * abs(res) { break }
            }
            return res
        }
        return log1p(x) - x
    }

    private static let lanczosNum: [Double] = [
        0.006061842346248906525783753964555936883222, 0.5098416655656676188125178644804694509993,
        19.51992788247617482847860966235652136208, 449.9445569063168119446858607650988409623,
        6955.999602515376140356310115515198987526, 75999.29304014542649875303443598909137092,
        601859.6171681098786670226533699352302507, 3481712.15498064590882071018964774556468,
        14605578.08768506808414169982791359218571, 43338889.32467613834773723740590533316085,
        86363131.28813859145546927288977868422342, 103794043.1163445451906271053616070238554,
        56906521.91347156388090791033559122686859,
    ]
    private static let lanczosDenom: [Double] = [
        1, 66, 1925, 32670, 357423, 2637558, 13339535, 45995730, 105258076, 150917976, 120543840, 39916800, 0,
    ]

    /// Lanczos sum scaled by exp(g), as a ratio of two degree-12 polynomials.
    private static func lanczosSumExpGScaled(_ x: Double) -> Double {
        let m = 12
        if abs(x) > 1 {
            // Evaluated in 1/x, coefficients taken from the far end.
            let y = 1 / x
            var num = lanczosNum[m]
            var den = lanczosDenom[m]
            var i = m - 1
            while i >= 0 {
                num = num * y + lanczosNum[i]
                den = den * y + lanczosDenom[i]
                i -= 1
            }
            return num / den
        }
        var num = lanczosNum[0]
        var den = lanczosDenom[0]
        for i in 1...m {
            num = num * x + lanczosNum[i]
            den = den * x + lanczosDenom[i]
        }
        return num / den
    }

    /// x^a * exp(-x) / Gamma(a).
    private static func igamFac(_ a: Double, _ x: Double) -> Double {
        if abs(a - x) > 0.4 * abs(a) {
            if a < machEp {
                // 1 / Gamma(a) is a to within rounding for so small an a.
                return exp(a * log(x) - x) * a
            }
            let ax = a * log(x) - x - lgam(a)
            if ax < -maxLog || a >= Double.greatestFiniteMagnitude / maxLog { return 0.0 }
            return exp(ax)
        }
        let fac = a + lanczosG - 0.5
        var res = (fac / exp(1.0)).squareRoot() / lanczosSumExpGScaled(a)
        if a < 200 && x < 200 {
            res *= exp(a - x) * pow(x / fac, a)
        } else {
            let num = x - a - lanczosG + 0.5
            res *= exp(a * log1pmx(num / fac) + x * (0.5 - lanczosG) / fac)
        }
        return res
    }

    private static func igamcContinuedFraction(_ a: Double, _ x: Double) -> Double {
        let ax = igamFac(a, x)
        if ax == 0.0 { return 0.0 }
        let big = 4.503599627370496e15
        let bigInv = 2.22044604925031308085e-16
        var y = 1.0 - a
        var z = (x - a) + 2.0
        var c = 0.0
        var pkm2 = 1.0
        var qkm2 = x
        var pkm1 = x + 1.0
        var qkm1 = z * x
        var ans = pkm1 / qkm1
        for _ in 0..<2000 {
            c += 1.0
            y += 1.0
            z += 2.0
            let yc = y * c
            let pk = pkm1 * z - pkm2 * yc
            let qk = qkm1 * z - qkm2 * yc
            var t = 1.0
            if qk != 0 {
                let r = pk / qk
                t = abs((ans - r) / r)
                ans = r
            }
            pkm2 = pkm1
            pkm1 = pk
            qkm2 = qkm1
            qkm1 = qk
            if abs(pk) > big {
                pkm2 *= bigInv
                pkm1 *= bigInv
                qkm2 *= bigInv
                qkm1 *= bigInv
            }
            if t <= machEp { break }
        }
        return ans * ax
    }

    private static func igamSeries(_ a: Double, _ x: Double) -> Double {
        let ax = igamFac(a, x)
        if ax == 0.0 { return 0.0 }
        var r = a
        var c = 1.0
        var ans = 1.0
        for _ in 0..<2000 {
            r += 1.0
            c *= x / r
            ans += c
            if c <= machEp * ans { break }
        }
        return ans * ax / a
    }

    private static func cephesExpm1(_ x: Double) -> Double {
        if !x.isFinite {
            if x.isNaN || x > 0 { return x }
            return -1.0
        }
        if x < -0.5 || x > 0.5 { return exp(x) - 1.0 }
        let xx = x * x
        var r = x * polevl(xx, [1.2617719307481059087798e-4, 3.0299440770744196129956e-2, 9.9999999999999999991025e-1])
        r = r / (polevl(xx, [
            3.0019850513866445504159e-6, 2.5244834034968410419224e-3, 2.2726554820815502876593e-1,
            2.0000000000000000000897e0,
        ]) - r)
        return r + r
    }

    private static func igamcSeries(_ a: Double, _ x: Double) -> Double {
        var fac = 1.0
        var sum = 0.0
        for n in 1..<2000 {
            fac *= -x / Double(n)
            let term = fac / (a + Double(n))
            sum += term
            if abs(term) <= machEp * abs(sum) { break }
        }
        let logx = log(x)
        let term = -cephesExpm1(a * logx - lgam1p(a))
        if a < machEp {
            return term - exp(a * logx) * a * sum
        }
        return term - exp(a * logx - lgam(a)) * sum
    }

    /// Temme's uniform expansion for a close to x.
    private static func asymptoticSeries(_ a: Double, _ x: Double, upper: Bool) -> Double {
        let lambda = x / a
        let sigma = (x - a) / a
        let sgn = upper ? 1.0 : -1.0
        var eta = 0.0
        if lambda > 1 {
            eta = (-2 * log1pmx(sigma)).squareRoot()
        } else if lambda < 1 {
            eta = -(-2 * log1pmx(sigma)).squareRoot()
        }
        var res = 0.5 * erfc(sgn * eta * (a / 2).squareRoot())

        let kCount = 25
        let nCount = 25
        var etapow = [Double](repeating: 0, count: nCount)
        etapow[0] = 1
        var maxpow = 0
        var sum = 0.0
        var afac = 1.0
        var absOldTerm = Double.infinity
        for k in 0..<kCount {
            var ck = igamAsympCoeff[k * nCount]
            for n in 1..<nCount {
                if n > maxpow {
                    etapow[n] = eta * etapow[n - 1]
                    maxpow += 1
                }
                let ckterm = igamAsympCoeff[k * nCount + n] * etapow[n]
                ck += ckterm
                if abs(ckterm) < machEp * abs(ck) { break }
            }
            let term = ck * afac
            let absTerm = abs(term)
            if absTerm > absOldTerm { break }
            sum += term
            if absTerm < machEp * abs(sum) { break }
            absOldTerm = absTerm
            afac /= a
        }
        res += sgn * exp(-0.5 * a * eta * eta) * sum / (2 * Double.pi * a).squareRoot()
        return res
    }

    /// Coefficients d[k][n] of the uniform expansion, 25 rows of 25, row-major.
    private static let igamAsympCoeff: [Double] = [
        -3.3333333333333333e-1, 8.3333333333333333e-2, -1.4814814814814815e-2, 1.1574074074074074e-3,
        3.527336860670194e-4, -1.7875514403292181e-4, 3.9192631785224378e-5, -2.1854485106799922e-6,
        -1.85406221071516e-6, 8.296711340953086e-7, -1.7665952736826079e-7, 6.7078535434014986e-9,
        1.0261809784240308e-8, -4.3820360184533532e-9, 9.1476995822367902e-10, -2.551419399494625e-11,
        -5.8307721325504251e-11, 2.4361948020667416e-11, -5.0276692801141756e-12, 1.1004392031956135e-13,
        3.3717632624009854e-13, -1.3923887224181621e-13, 2.8534893807047443e-14, -5.1391118342425726e-16,
        -1.9752288294349443e-15,
        -1.8518518518518519e-3, -3.4722222222222222e-3, 2.6455026455026455e-3, -9.9022633744855967e-4,
        2.0576131687242798e-4, -4.0187757201646091e-7, -1.8098550334489978e-5, 7.6491609160811101e-6,
        -1.6120900894563446e-6, 4.6471278028074343e-9, 1.378633446915721e-7, -5.752545603517705e-8,
        1.1951628599778147e-8, -1.7543241719747648e-11, -1.0091543710600413e-9, 4.1627929918425826e-10,
        -8.5639070264929806e-11, 6.0672151016047586e-14, 7.1624989648114854e-12, -2.9331866437714371e-12,
        5.9966963656836887e-13, -2.1671786527323314e-16, -4.9783399723692616e-14, 2.0291628823713425e-14,
        -4.13125571381061e-15,
        4.1335978835978836e-3, -2.6813271604938272e-3, 7.7160493827160494e-4, 2.0093878600823045e-6,
        -1.0736653226365161e-4, 5.2923448829120125e-5, -1.2760635188618728e-5, 3.4235787340961381e-8,
        1.3721957309062933e-6, -6.298992138380055e-7, 1.4280614206064242e-7, -2.0477098421990866e-10,
        -1.4092529910867521e-8, 6.228974084922022e-9, -1.3670488396617113e-9, 9.4283561590146782e-13,
        1.2872252400089318e-10, -5.5645956134363321e-11, 1.1975935546366981e-11, -4.1689782251838635e-15,
        -1.0940640427884594e-12, 4.6622399463901357e-13, -9.905105763906906e-14, 1.8931876768373515e-17,
        8.8592218725911273e-15,
        6.4943415637860082e-4, 2.2947209362139918e-4, -4.6918949439525571e-4, 2.6772063206283885e-4,
        -7.5618016718839764e-5, -2.3965051138672967e-7, 1.1082654115347302e-5, -5.6749528269915966e-6,
        1.4230900732435884e-6, -2.7861080291528142e-11, -1.6958404091930277e-7, 8.0994649053880824e-8,
        -1.9111168485973654e-8, 2.3928620439808118e-12, 2.0620131815488798e-9, -9.4604966618551322e-10,
        2.1541049775774908e-10, -1.388823336813903e-14, -2.1894761681963939e-11, 9.7909989511716851e-12,
        -2.1782191880180962e-12, 6.2088195734079014e-17, 2.126978363279737e-13, -9.3446887915174333e-14,
        2.0453671226782849e-14,
        -8.618882909167117e-4, 7.8403922172006663e-4, -2.9907248030319018e-4, -1.4638452578843418e-6,
        6.6414982154651222e-5, -3.9683650471794347e-5, 1.1375726970678419e-5, 2.5074972262375328e-10,
        -1.6954149536558306e-6, 8.9075075322053097e-7, -2.2929348340008049e-7, 2.956794137544049e-11,
        2.8865829742708784e-8, -1.4189739437803219e-8, 3.4463580499464897e-9, -2.3024517174528067e-13,
        -3.9409233028046405e-10, 1.8602338968504502e-10, -4.356323005056618e-11, 1.2786001016296231e-15,
        4.6792750266579195e-12, -2.1492464706134829e-12, 4.9088156148096522e-13, -6.3385914848915603e-18,
        -5.0453320690800944e-14,
        -3.3679855336635815e-4, -6.9728137583658578e-5, 2.7727532449593921e-4, -1.9932570516188848e-4,
        6.7977804779372078e-5, 1.419062920643967e-7, -1.3594048189768693e-5, 8.0184702563342015e-6,
        -2.2914811765080952e-6, -3.252473551298454e-10, 3.4652846491085265e-7, -1.8447187191171343e-7,
        4.8240967037894181e-8, -1.7989466721743515e-14, -6.3061945000135234e-9, 3.1624176287745679e-9,
        -7.8409242536974293e-10, 5.1926791652540407e-15, 9.3589442423067836e-11, -4.5134262161632782e-11,
        1.0799129993116827e-11, -3.661886712685252e-17, -1.210902069055155e-12, 5.6807435849905643e-13,
        -1.3249659916340829e-13,
        5.3130793646399222e-4, -5.9216643735369388e-4, 2.7087820967180448e-4, 7.9023532326603279e-7,
        -8.1539693675619688e-5, 5.6116827531062497e-5, -1.8329116582843376e-5, -3.0796134506033048e-9,
        3.4651553688036091e-6, -2.0291327396058604e-6, 5.7887928631490037e-7, 2.338630673826657e-13,
        -8.8286007463304835e-8, 4.7435958880408128e-8, -1.2545415020710382e-8, 8.6496488580102925e-14,
        1.6846058979264063e-9, -8.5754928235775947e-10, 2.1598224929232125e-10, -7.6132305204761539e-16,
        -2.6639822008536144e-11, 1.3065700536611057e-11, -3.1799163902367977e-12, 4.7109761213674315e-18,
        3.6902800842763467e-13,
        3.4436760689237767e-4, 5.1717909082605922e-5, -3.3493161081142236e-4, 2.812695154763237e-4,
        -1.0976582244684731e-4, -1.2741009095484485e-7, 2.7744451511563644e-5, -1.8263488805711333e-5,
        5.7876949497350524e-6, 4.9387589339362704e-10, -1.0595367014026043e-6, 6.1667143761104075e-7,
        -1.7562973359060462e-7, -1.2974473287015439e-12, 2.695423606288966e-8, -1.4578352908731271e-8,
        3.887645959386175e-9, -3.8810022510194121e-17, -5.3279941738772867e-10, 2.7437977643314845e-10,
        -6.9957960920705679e-11, 2.5899863874868481e-17, 8.8566890996696381e-12, -4.403168815871311e-12,
        1.0865561947091654e-12,
        -6.5262391859530942e-4, 8.3949872067208728e-4, -4.3829709854172101e-4, -6.969091458420552e-7,
        1.6644846642067548e-4, -1.2783517679769219e-4, 4.6299532636913043e-5, 4.5579098679227077e-9,
        -1.0595271125805195e-5, 6.7833429048651666e-6, -2.1075476666258804e-6, -1.7213731432817145e-11,
        3.7735877416110979e-7, -2.1867506700122867e-7, 6.2202288040189269e-8, 6.5977038267330006e-16,
        -9.5903864974256858e-9, 5.2132144922808078e-9, -1.3991589583935709e-9, 5.382058999060575e-16,
        1.9484714275467745e-10, -1.0127287556389682e-10, 2.6077347197254926e-11, -5.0904186999932993e-18,
        -3.3721464474854592e-12,
        -5.9676129019274625e-4, -7.2048954160200106e-5, 6.7823088376673284e-4, -6.4014752602627585e-4,
        2.7750107634328704e-4, 1.8197008380465151e-7, -8.4795071170685032e-5, 6.105192082501531e-5,
        -2.1073920183404862e-5, -8.8585890141255994e-10, 4.5284535953805377e-6, -2.8427815022504408e-6,
        8.7082341778646412e-7, 3.6886101871706965e-12, -1.5344695190702061e-7, 8.862466778790695e-8,
        -2.5184812301826817e-8, -1.0225912098215092e-14, 3.8969470758154777e-9, -2.1267304792235635e-9,
        5.7370135528051385e-10, -1.887749850169741e-19, -8.0931538694657866e-11, 4.2382723283449199e-11,
        -1.1002224534207726e-11,
        1.3324454494800656e-3, -1.9144384985654775e-3, 1.1089369134596637e-3, 9.932404122642299e-7,
        -5.0874501293093199e-4, 4.2735056665392884e-4, -1.6858853767910799e-4, -8.1301893922784998e-9,
        4.5284402370562147e-5, -3.127053674781734e-5, 1.044986828530338e-5, 4.8435226265680926e-11,
        -2.1482565873456258e-6, 1.329369701097492e-6, -4.0295693092101029e-7, -1.7567877666323291e-13,
        7.0145043163668257e-8, -4.040787734999483e-8, 1.1474026743371963e-8, 3.9642746853563325e-18,
        -1.7804938269892714e-9, 9.7480262548731646e-10, -2.6405338676507616e-10, 5.794875163403742e-18,
        3.7647749553543836e-11,
        1.579727660730835e-3, 1.6251626278391582e-4, -2.0633421035543276e-3, 2.1389686185689098e-3,
        -1.0108559391263003e-3, -3.9912705529919201e-7, 3.6235025084764691e-4, -2.8143901463712154e-4,
        1.0449513336495887e-4, 2.1211418491830297e-9, -2.5779417251947842e-5, 1.7281818956040463e-5,
        -5.6413773872904282e-6, -1.1024320105776174e-11, 1.1223224418895175e-6, -6.8693396379526735e-7,
        2.0653236975414887e-7, 4.6714772409838506e-14, -3.5609886164949055e-8, 2.0470855345905963e-8,
        -5.8091738633283358e-9, -1.332821287582869e-16, 9.0354604391335133e-10, -4.9598782517330834e-10,
        1.3481607129399749e-10,
        -4.0725121195140166e-3, 6.4033628338080698e-3, -4.0410161081676618e-3, -2.183732802866233e-6,
        2.1740441801254639e-3, -1.9700440518418892e-3, 8.3595469747962458e-4, 1.9445447567109655e-8,
        -2.5779387120421696e-4, 1.9009987368139304e-4, -6.7696499937438965e-5, -1.4440629666426572e-10,
        1.5712512518742269e-5, -1.0304008744776893e-5, 3.304517767401387e-6, 7.9829760242325709e-13,
        -6.4097794149313004e-7, 3.8894624761300056e-7, -1.1618347644948869e-7, -2.816808630596451e-15,
        1.9878012911297093e-8, -1.1407719956357511e-8, 3.2355857064185555e-9, 4.1759468293455945e-20,
        -5.0423112718105824e-10,
        -5.9475779383993003e-3, -5.4016476789260452e-4, 8.7910413550767898e-3, -9.8576315587856125e-3,
        5.0134695031021538e-3, 1.2807521786221875e-6, -2.0626019342754683e-3, 1.7109128573523058e-3,
        -6.7695312714133799e-4, -6.9011545676562133e-9, 1.8855128143995902e-4, -1.3395215663491969e-4,
        4.6263183033528039e-5, 4.0034230613321351e-11, -1.0255652921494033e-5, 6.612086372797651e-6,
        -2.0913022027253008e-6, -2.0951775649603837e-13, 3.9756029041993247e-7, -2.3956211978815887e-7,
        7.1182883382145864e-8, 8.925574873053455e-16, -1.2101547235064676e-8, 6.9350618248334386e-9,
        -1.9661464453856102e-9,
        1.7402027787522711e-2, -2.9527880945699121e-2, 2.0045875571402799e-2, 7.0289515966903407e-6,
        -1.2375421071343148e-2, 1.1976293444235254e-2, -5.4156038466518525e-3, -6.3290893396418616e-8,
        1.8855118129005065e-3, -1.473473274825001e-3, 5.5515810097708387e-4, 5.2406834412550662e-10,
        -1.4357913535784836e-4, 9.9181293224943297e-5, -3.3460834749478311e-5, -3.5755837291098993e-12,
        7.1560851960630076e-6, -4.5516802628155526e-6, 1.4236576649271475e-6, 1.8803149082089664e-14,
        -2.6623403898929211e-7, 1.5950642189595716e-7, -4.7187514673841102e-8, -6.5107872958755177e-17,
        7.9795091026746235e-9,
        3.0249124160905891e-2, 2.4817436002649977e-3, -4.9939134373457022e-2, 5.9915643009307869e-2,
        -3.2483207601623391e-2, -5.7212968652103441e-6, 1.5085251778569354e-2, -1.3261324005088445e-2,
        5.5515262632426148e-3, 3.0263182257030016e-8, -1.7229548406756723e-3, 1.2893570099929637e-3,
        -4.6845138348319876e-4, -1.830259937893045e-10, 1.1449739014822654e-4, -7.7378565221244477e-5,
        2.5625836246985201e-5, 1.0766165333192814e-12, -5.3246809282422621e-6, 3.349634863064464e-6,
        -1.0381253128684018e-6, -5.608909920621128e-15, 1.9150821930676591e-7, -1.1418365800203486e-7,
        3.3654425209171788e-8,
        -9.9051020880159045e-2, 1.7954011706123486e-1, -1.2989606383463778e-1, -3.1478872752284357e-5,
        9.0510635276848131e-2, -9.2828824411184397e-2, 4.4412112839877808e-2, 2.7779236316835888e-7,
        -1.7229543805449697e-2, 1.4182925050891573e-2, -5.6214161633747336e-3, -2.39598509186381e-9,
        1.6029634366079908e-3, -1.1606784674435773e-3, 4.1001337768153873e-4, 1.8365800754090661e-11,
        -9.5844256563655903e-5, 6.3643062337764708e-5, -2.076250624489065e-5, -1.1806020912804483e-13,
        4.2131808239120649e-6, -2.6262241337012467e-6, 8.0770620494930662e-7, 6.0125912123632725e-16,
        -1.4729737374018841e-7,
        -1.9994542198219728e-1, -1.5056113040026424e-2, 3.6470239469348489e-1, -4.6435192311733545e-1,
        2.6640934719197893e-1, 3.4038266027147191e-5, -1.3784338709329624e-1, 1.276467178337056e-1,
        -5.6213828755200985e-2, -1.753150885483011e-7, 1.9235592956768113e-2, -1.5088821281095315e-2,
        5.7401854451350123e-3, 1.0622382710310225e-9, -1.5335082692563998e-3, 1.0819320643228214e-3,
        -3.7372510193945659e-4, -6.6170909729031985e-12, 8.4263617380909628e-5, -5.5150706827483479e-5,
        1.7769536448348069e-5, 3.8827923210205533e-14, -3.53513697488768e-6, 2.1865832130045269e-6,
        -6.6812849447625594e-7,
        7.2438608504029431e-1, -1.3918010932653375, 1.0654143352413968, 1.876173868950258e-4,
        -8.2705501176152696e-1, 8.9352433347828414e-1, -4.4971003995291339e-1, -1.6107401567546652e-6,
        1.9235590165271091e-1, -1.6597702160042609e-1, 6.8882222681814333e-2, 1.3910091724608687e-8,
        -2.146911561508663e-2, 1.6228980898865892e-2, -5.9796016172584256e-3, -1.1287469112826745e-10,
        1.5167451119784857e-3, -1.0478634293553899e-3, 3.5539072889126421e-4, 8.1704322111801517e-13,
        -7.7773013442452395e-5, 5.0291413897007722e-5, -1.6035083867000518e-5, 1.2469354315487605e-14,
        3.1369106244517615e-6,
        1.6668949727276811, 1.165462765994632e-1, -3.3288393225018906, 4.4692325482864037,
        -2.6977693045875807, -2.600667859891061e-4, 1.5389017615694539, -1.4937962361134612,
        6.8881964633233148e-1, 1.3077482004552385e-6, -2.5762963325596288e-1, 2.1097676102125449e-1,
        -8.3714408359219882e-2, -7.7920428881354753e-9, 2.4267923064833599e-2, -1.7813678334552311e-2,
        6.3970330388900056e-3, 4.9430807090480523e-11, -1.5554602758465635e-3, 1.0561196919903214e-3,
        -3.5277184460472902e-4, 9.3002334645022459e-14, 7.5285855026557172e-5, -4.8186515569156351e-5,
        1.5227271505597605e-5,
        -6.6188298861372935, 1.3397985455142589e+1, -1.0789350606845146e+1, -1.4352254537875018e-3,
        9.2333694596189809, -1.0456552819547769e+1, 5.5105526029033471, 1.2024439690716742e-5,
        -2.5762961164755816, 2.3207442745387179, -1.0045728797216284, -1.0207833290021914e-7,
        3.3975092171169466e-1, -2.6720517450757468e-1, 1.0235252851562706e-1, 8.4329730484871625e-10,
        -2.7998284958442595e-2, 2.0066274144976813e-2, -7.0554368915086242e-3, 1.9402238183698188e-12,
        1.6562888105449611e-3, -1.1082898580743683e-3, 3.654545161310169e-4, -5.1290032026971794e-11,
        -7.6340103696869031e-5,
        -1.7112706061976095e+1, -1.1208044642899116, 3.7131966511885444e+1, -5.2298271025348962e+1,
        3.3058589696624618e+1, 2.4791298976200222e-3, -2.061089403411526e+1, 2.088672775145582e+1,
        -1.0045703956517752e+1, -1.2238783449063012e-5, 4.0770134274221141, -3.473667358470195,
        1.4329352617312006, 7.1359914411879712e-8, -4.4797257159115612e-1, 3.4112666080644461e-1,
        -1.2699786326594923e-1, -2.8953677269081528e-10, 3.3125776278259863e-2, -2.3274087021036101e-2,
        8.0399993503648882e-3, -1.177805216235265e-9, -1.8321624891071668e-3, 1.2108282933588665e-3,
        -3.9479941246822517e-4,
        7.389033153567425e+1, -1.5680141270402273e+2, 1.322177542759164e+2, 1.3692876877324546e-2,
        -1.2366496885920151e+2, 1.4620689391062729e+2, -8.0365587724865346e+1, -1.1259851148881298e-4,
        4.0770132196179938e+1, -3.8210340013273034e+1, 1.719522294277362e+1, 9.3519707955168356e-7,
        -6.2716159907747034, 5.1168999071852637, -2.0319658112299095, -4.9507215582761543e-9,
        5.9626397294332597e-1, -4.4220765337238094e-1, 1.6079998700166273e-1, -2.4733786203223402e-8,
        -4.0307574759979762e-2, 2.7849050747097869e-2, -9.4751858992054221e-3, 6.419922235909132e-6,
        2.1250180774699461e-3,
        2.1216837098382522e+2, 1.3107863022633868e+1, -4.9698285932871748e+2, 7.3121595266969204e+2,
        -4.8213821720890847e+2, -2.8817248692894889e-2, 3.2616720302947102e+2, -3.4389340280087117e+2,
        1.7195193870816232e+2, 1.4038077378096158e-4, -7.52594195897599e+1, 6.651969984520934e+1,
        -2.8447519748152462e+1, -7.613702615875391e-7, 9.5402237105304373, -7.5175301113311376,
        2.8943997568871961, -4.6612194999538201e-7, -8.0615149598794088e-1, 5.8483006570631029e-1,
        -2.0845408972964956e-1, 1.4765818959305817e-4, 5.1000433863753019e-2, -3.3066252141883665e-2,
        1.5109265210467774e-2,
        -9.8959643098322368e+2, 2.1925555360905233e+3, -1.9283586782723356e+3, -1.5925738122215253e-1,
        1.9569985945919857e+3, -2.4072514765081556e+3, 1.3756149959336496e+3, 1.2920735237496668e-3,
        -7.525941715948055e+2, 7.3171668742208716e+2, -3.4137023466220065e+2, -9.9857390260608043e-6,
        1.3356313181291573e+2, -1.1276295161252794e+2, 4.6310396098204458e+1, -7.9237387133614756e-6,
        -1.4510726927018646e+1, 1.1111771248100563e+1, -4.1690817945270892, 3.1008219800117808e-3,
        1.1220095449981468, -7.6052379926149916e-1, 3.6262236505085254e-1, 2.216867741940747e-1,
        4.8683443692930507e-1,
    ]
}

/// `np.random.default_rng(seed)`: SeedSequence feeding PCG64 (XSL-RR 128/64), with the
/// Generator methods the engine calls. Streams are identical to NumPy's.
public struct NumPyRandom {
    private var stateHi: UInt64 = 0
    private var stateLo: UInt64 = 0
    private var incHi: UInt64 = 0
    private var incLo: UInt64 = 0
    private var hasUInt32 = false
    private var bufferedUInt32: UInt32 = 0

    private static let multHi: UInt64 = 2_549_297_995_355_413_924
    private static let multLo: UInt64 = 4_865_540_595_714_422_341

    public init(seed: UInt64) {
        let words = NumPyRandom.seedSequenceState(entropy: seed, count: 8)
        func u64(_ i: Int) -> UInt64 { UInt64(words[2 * i]) | (UInt64(words[2 * i + 1]) << 32) }
        let seedHi = u64(0)
        let seedLo = u64(1)
        let seqHi = u64(2)
        let seqLo = u64(3)
        incHi = (seqHi << 1) | (seqLo >> 63)
        incLo = (seqLo << 1) | 1
        step()
        let (lo, carry) = stateLo.addingReportingOverflow(seedLo)
        stateLo = lo
        stateHi = stateHi &+ seedHi &+ (carry ? 1 : 0)
        step()
    }

    /// `SeedSequence(entropy).generate_state(count, np.uint32)`.
    static func seedSequenceState(entropy: UInt64, count: Int) -> [UInt32] {
        var entropyWords: [UInt32] = [UInt32(truncatingIfNeeded: entropy)]
        if entropy >> 32 != 0 { entropyWords.append(UInt32(truncatingIfNeeded: entropy >> 32)) }

        var hashConst: UInt32 = 0x43b0_d7e5
        func hashmix(_ value: UInt32) -> UInt32 {
            var v = value ^ hashConst
            hashConst = hashConst &* 0x931e_8875
            v = v &* hashConst
            v ^= v >> 16
            return v
        }
        func mix(_ x: UInt32, _ y: UInt32) -> UInt32 {
            var r = (0xca01_f9dd &* x) &- (0x4973_f715 &* y)
            r ^= r >> 16
            return r
        }
        var pool = [UInt32](repeating: 0, count: 4)
        for i in 0..<4 {
            pool[i] = hashmix(i < entropyWords.count ? entropyWords[i] : 0)
        }
        for src in 0..<4 {
            for dst in 0..<4 where src != dst {
                pool[dst] = mix(pool[dst], hashmix(pool[src]))
            }
        }
        if entropyWords.count > 4 {
            for src in 4..<entropyWords.count {
                for dst in 0..<4 {
                    pool[dst] = mix(pool[dst], hashmix(entropyWords[src]))
                }
            }
        }

        var out = [UInt32](repeating: 0, count: count)
        var outConst: UInt32 = 0x8b51_f9dd
        for i in 0..<count {
            var v = pool[i % 4]
            v ^= outConst
            outConst = outConst &* 0x58f3_8ded
            v = v &* outConst
            v ^= v >> 16
            out[i] = v
        }
        return out
    }

    @inline(__always)
    private mutating func step() {
        let full = stateLo.multipliedFullWidth(by: NumPyRandom.multLo)
        var hi = full.high &+ stateHi &* NumPyRandom.multLo &+ stateLo &* NumPyRandom.multHi
        let (lo, carry) = full.low.addingReportingOverflow(incLo)
        hi = hi &+ incHi &+ (carry ? 1 : 0)
        stateHi = hi
        stateLo = lo
    }

    /// The next 64 raw bits.
    @inline(__always)
    public mutating func nextUInt64() -> UInt64 {
        step()
        let x = stateHi ^ stateLo
        let rot = stateHi >> 58
        return (x >> rot) | (x << ((64 &- rot) & 63))
    }

    /// The next 32 bits. One 64-bit draw serves two calls, low half first.
    @inline(__always)
    public mutating func nextUInt32() -> UInt32 {
        if hasUInt32 {
            hasUInt32 = false
            return bufferedUInt32
        }
        let next = nextUInt64()
        hasUInt32 = true
        bufferedUInt32 = UInt32(truncatingIfNeeded: next >> 32)
        return UInt32(truncatingIfNeeded: next)
    }

    /// `Generator.random()`: a double in [0, 1).
    public mutating func nextDouble() -> Double {
        Double(nextUInt64() >> 11) * (1.0 / 9007199254740992.0)
    }

    /// A uniform integer in 0...max by masked rejection, as the shuffle draws it.
    @inline(__always)
    mutating func interval(_ max: UInt64) -> UInt64 {
        if max == 0 { return 0 }
        var mask = max
        mask |= mask >> 1
        mask |= mask >> 2
        mask |= mask >> 4
        mask |= mask >> 8
        mask |= mask >> 16
        mask |= mask >> 32
        var value: UInt64
        if max <= 0xffff_ffff {
            repeat { value = UInt64(nextUInt32()) & mask } while value > max
        } else {
            repeat { value = nextUInt64() & mask } while value > max
        }
        return value
    }

    /// `Generator.shuffle` on a one-dimensional array.
    public mutating func shuffle<T>(_ a: inout [T]) {
        let n = a.count
        if n < 2 { return }
        a.withUnsafeMutableBufferPointer { buf in
            var i = n - 1
            while i >= 1 {
                let j = Int(interval(UInt64(i)))
                buf.swapAt(i, j)
                i -= 1
            }
        }
    }

    /// `Generator.permutation(n)`.
    public mutating func permutation(_ n: Int) -> [Int] {
        var a = Array(0..<Swift.max(n, 0))
        shuffle(&a)
        return a
    }

    /// `Generator.permutation(x)` for a one-dimensional array: a shuffled copy.
    public mutating func permutation<T>(_ x: [T]) -> [T] {
        var a = x
        shuffle(&a)
        return a
    }

    /// `Generator.integers(low, high)` for one int64 draw, `high` exclusive (Lemire rejection).
    public mutating func integers(_ low: Int64, _ high: Int64) -> Int64 {
        let range = UInt64(bitPattern: high &- 1 &- low)
        let offset = UInt64(bitPattern: low)
        if range == 0 { return low }
        if range <= 0xffff_ffff {
            if range == 0xffff_ffff {
                return Int64(bitPattern: offset &+ UInt64(nextUInt32()))
            }
            let excl = UInt32(range) + 1
            var m = UInt64(nextUInt32()) * UInt64(excl)
            var leftover = UInt32(truncatingIfNeeded: m)
            if leftover < excl {
                let threshold = (UInt32.max - UInt32(range)) % excl
                while leftover < threshold {
                    m = UInt64(nextUInt32()) * UInt64(excl)
                    leftover = UInt32(truncatingIfNeeded: m)
                }
            }
            return Int64(bitPattern: offset &+ (m >> 32))
        }
        if range == UInt64.max {
            return Int64(bitPattern: offset &+ nextUInt64())
        }
        let excl = range + 1
        var m = nextUInt64().multipliedFullWidth(by: excl)
        if m.low < excl {
            let threshold = (UInt64.max - range) % excl
            while m.low < threshold {
                m = nextUInt64().multipliedFullWidth(by: excl)
            }
        }
        return Int64(bitPattern: offset &+ m.high)
    }
}
