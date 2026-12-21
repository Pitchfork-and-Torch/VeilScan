import Foundation

/// Small dense decompositions in Double, standing in for the `numpy.linalg` calls of the detectors.
public enum LinearAlgebra {
    /// One-sided Jacobi: rotates the columns of `w` (column-major, `m` rows, `n` columns) until they
    /// are mutually orthogonal. Afterwards column j is (left singular vector j) * (singular value j),
    /// in no particular order. When `v` is given (column-major, n x n, identity on entry) it
    /// accumulates the rotations, so its columns become the right singular vectors.
    static func orthogonalizeColumns(
        _ w: UnsafeMutablePointer<Double>, m: Int, n: Int, v: UnsafeMutablePointer<Double>? = nil,
        tolerance: Double = 0, maxSweeps: Int = 60
    ) {
        if n < 2 || m < 1 { return }
        let tol = tolerance > 0 ? tolerance : Double.ulpOfOne * Double(m).squareRoot()
        var norms = [Double](repeating: 0, count: n)
        for j in 0..<n {
            let c = w + j * m
            var s = 0.0
            for i in 0..<m { s += c[i] * c[i] }
            norms[j] = s
        }
        for _ in 0..<maxSweeps {
            var rotated = false
            for p in 0..<n - 1 {
                let cp = w + p * m
                for q in p + 1..<n {
                    let cq = w + q * m
                    let alpha = norms[p]
                    let beta = norms[q]
                    if alpha == 0 || beta == 0 { continue }
                    var gamma = 0.0
                    for i in 0..<m { gamma += cp[i] * cq[i] }
                    if abs(gamma) <= tol * (alpha * beta).squareRoot() { continue }
                    rotated = true
                    let zeta = (beta - alpha) / (2 * gamma)
                    let t = (zeta >= 0 ? 1.0 : -1.0) / (abs(zeta) + (1 + zeta * zeta).squareRoot())
                    let c = 1 / (1 + t * t).squareRoot()
                    let s = c * t
                    var na = 0.0
                    var nb = 0.0
                    for i in 0..<m {
                        let a = cp[i]
                        let b = cq[i]
                        let x = c * a - s * b
                        let y = s * a + c * b
                        cp[i] = x
                        cq[i] = y
                        na += x * x
                        nb += y * y
                    }
                    norms[p] = na
                    norms[q] = nb
                    if let v {
                        let vp = v + p * n
                        let vq = v + q * n
                        for i in 0..<n {
                            let a = vp[i]
                            let b = vq[i]
                            vp[i] = c * a - s * b
                            vq[i] = s * a + c * b
                        }
                    }
                }
            }
            if !rotated { break }
        }
    }

    /// Singular values, largest first, of a `rows` x `cols` matrix given row-major.
    /// Stands in for `numpy.linalg.svd(a, compute_uv=False)`.
    public static func singularValues(_ a: [Double], rows: Int, cols: Int, tolerance: Double = 0) -> [Double] {
        precondition(a.count == rows * cols, "matrix size mismatch")
        if rows == 0 || cols == 0 { return [] }
        // Rotate whichever side has fewer vectors; the singular values are the same.
        let byColumns = cols <= rows
        let n = byColumns ? cols : rows
        let m = byColumns ? rows : cols
        var w = [Double](repeating: 0, count: m * n)
        if byColumns {
            for r in 0..<rows { for c in 0..<cols { w[c * m + r] = a[r * cols + c] } }
        } else {
            w = a
        }
        var out = [Double](repeating: 0, count: n)
        w.withUnsafeMutableBufferPointer { p in
            orthogonalizeColumns(p.baseAddress!, m: m, n: n, tolerance: tolerance)
            for j in 0..<n {
                var s = 0.0
                for i in 0..<m { s += p[j * m + i] * p[j * m + i] }
                out[j] = s.squareRoot()
            }
        }
        out.sort(by: >)
        return out
    }

    /// Upper triangle R (cols x cols, row-major) of the Householder QR of a `rows` x `cols`
    /// matrix with `rows >= cols`, given column-major. The input is overwritten.
    static func householderR(_ a: UnsafeMutablePointer<Double>, rows: Int, cols: Int) -> [Double] {
        var r = [Double](repeating: 0, count: cols * cols)
        for j in 0..<cols {
            let col = a + j * rows
            var norm2 = 0.0
            for i in j..<rows { norm2 += col[i] * col[i] }
            let norm = norm2.squareRoot()
            if norm == 0 {
                for c in j + 1..<cols { r[j * cols + c] = (a + c * rows)[j] }
                continue
            }
            let alpha = col[j] >= 0 ? -norm : norm
            // v = x - alpha e1, kept in place below the diagonal.
            col[j] -= alpha
            var vnorm2 = 0.0
            for i in j..<rows { vnorm2 += col[i] * col[i] }
            r[j * cols + j] = alpha
            if vnorm2 > 0 {
                let scale = 2 / vnorm2
                for c in j + 1..<cols {
                    let other = a + c * rows
                    var dot = 0.0
                    for i in j..<rows { dot += col[i] * other[i] }
                    let f = dot * scale
                    for i in j..<rows { other[i] -= f * col[i] }
                }
            }
            for c in j + 1..<cols { r[j * cols + c] = (a + c * rows)[j] }
        }
        return r
    }

    /// Singular values and right singular vectors of the economy SVD of a `rows` x `cols`
    /// matrix given row-major. `vt` holds min(rows, cols) rows of `cols` entries, largest
    /// singular value first, like `numpy.linalg.svd(a, full_matrices=False)`. The sign of each
    /// vector is arbitrary. A vector whose singular value is exactly zero is all zeros.
    public static func rightSingularVectors(_ a: [Double], rows: Int, cols: Int) -> (s: [Double], vt: [Double]) {
        precondition(a.count == rows * cols, "matrix size mismatch")
        let k = min(rows, cols)
        if k == 0 { return ([], []) }
        // Work on the transpose (or on R transposed after a QR step): its left singular
        // vectors are the right singular vectors wanted, and they fall out as the
        // normalized columns, with no accumulated rotations.
        var w: [Double]
        if rows > cols {
            var colMajor = [Double](repeating: 0, count: rows * cols)
            a.withUnsafeBufferPointer { src in
                colMajor.withUnsafeMutableBufferPointer { dst in
                    for r in 0..<rows {
                        let row = src.baseAddress! + r * cols
                        for c in 0..<cols { dst[c * rows + r] = row[c] }
                    }
                }
            }
            let r = colMajor.withUnsafeMutableBufferPointer { householderR($0.baseAddress!, rows: rows, cols: cols) }
            // Column j of the transpose of R is row j of R.
            w = r
        } else {
            // Column j of the transpose of A is row j of A.
            w = a
        }
        var norms = [Double](repeating: 0, count: k)
        w.withUnsafeMutableBufferPointer { p in
            orthogonalizeColumns(p.baseAddress!, m: cols, n: k)
            for j in 0..<k {
                var s = 0.0
                for i in 0..<cols { s += p[j * cols + i] * p[j * cols + i] }
                norms[j] = s.squareRoot()
            }
        }
        let order = (0..<k).sorted { norms[$0] > norms[$1] || (norms[$0] == norms[$1] && $0 < $1) }
        var s = [Double](repeating: 0, count: k)
        var vt = [Double](repeating: 0, count: k * cols)
        for (dst, src) in order.enumerated() {
            s[dst] = norms[src]
            if norms[src] > 0 {
                let inv = 1 / norms[src]
                for i in 0..<cols { vt[dst * cols + i] = w[src * cols + i] * inv }
            }
        }
        return (s, vt)
    }

    /// Minimum-norm least-squares solution of a x = b, for a `rows` x `cols` matrix given
    /// row-major. Stands in for `numpy.linalg.lstsq(a, b, rcond=None)[0]`.
    public static func leastSquares(_ a: [Double], rows: Int, cols: Int, _ b: [Double]) -> [Double] {
        precondition(a.count == rows * cols && b.count == rows, "matrix size mismatch")
        if cols == 0 { return [] }
        var w = [Double](repeating: 0, count: rows * cols)
        for r in 0..<rows { for c in 0..<cols { w[c * rows + r] = a[r * cols + c] } }
        var v = [Double](repeating: 0, count: cols * cols)
        for i in 0..<cols { v[i * cols + i] = 1 }
        var x = [Double](repeating: 0, count: cols)
        w.withUnsafeMutableBufferPointer { wp in
            v.withUnsafeMutableBufferPointer { vp in
                orthogonalizeColumns(wp.baseAddress!, m: rows, n: cols, v: vp.baseAddress!)
                var sigma2 = [Double](repeating: 0, count: cols)
                var largest = 0.0
                for j in 0..<cols {
                    var s = 0.0
                    for i in 0..<rows { s += wp[j * rows + i] * wp[j * rows + i] }
                    sigma2[j] = s
                    largest = max(largest, s)
                }
                // rcond = eps * max(rows, cols), applied to singular values.
                let rcond = Double.ulpOfOne * Double(max(rows, cols))
                let cutoff2 = largest * rcond * rcond
                for j in 0..<cols where sigma2[j] > cutoff2 && sigma2[j] > 0 {
                    var dot = 0.0
                    for i in 0..<rows { dot += wp[j * rows + i] * b[i] }
                    let f = dot / sigma2[j]
                    for i in 0..<cols { x[i] += f * vp[j * cols + i] }
                }
            }
        }
        return x
    }
}
