import Foundation

/// Local foundation-style anomaly: patch PCA reconstruction. Port of `veilscan.detectors.foundation`.
public struct FoundationDetector: Detector {
    public let name = "foundation"
    public let tier = "foundation"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        let gray = DSP.toGray(image)
        let (err, heatmap) = FoundationDetector.patchPCAResidual(gray, patch: 8, stride: 8, k: 12)
        let score = DSP.scoreFromStat(err, center: 18.0, scale: 12.0)
        var extras = JSONObject()
        extras["pca_recon_mse"] = .double(err)
        let expl =
            "Patch-PCA reconstruction residual MSE=\(PyFormat.fixed(err, 3)). "
            + "Local stand-in for VFM anomaly; DINOv2/CLIP not downloaded by default."
        return DetectionResult(
            detector: name, score: score, confidence: 0.5, explanation: expl, heatmap: heatmap, extras: extras,
            tier: tier
        ).clamped()
    }

    /// Mean squared error of rebuilding each patch from the top `k` principal directions
    /// of all patches, and a per-pixel map of it.
    static func patchPCAResidual(_ gray: Plane, patch: Int, stride: Int, k: Int) -> (Double, Plane) {
        let h = gray.height
        let w = gray.width
        let ys = h >= patch ? Array(Swift.stride(from: 0, through: h - patch, by: stride)) : []
        let xs = w >= patch ? Array(Swift.stride(from: 0, through: w - patch, by: stride)) : []
        let n = ys.count * xs.count
        let dim = patch * patch
        if n < k + 2 { return (0.0, Plane(width: w, height: h)) }

        var x = [Double](repeating: 0, count: n * dim)
        gray.data.withUnsafeBufferPointer { g in
            x.withUnsafeMutableBufferPointer { xp in
                var row = 0
                for y in ys {
                    for x0 in xs {
                        for dy in 0..<patch {
                            let src = (y + dy) * w + x0
                            for dx in 0..<patch { xp[row * dim + dy * patch + dx] = g[src + dx] }
                        }
                        row += 1
                    }
                }
            }
        }
        // A reduction down the rows is a plain running sum in NumPy.
        var mean = [Double](repeating: 0, count: dim)
        for r in 0..<n {
            for c in 0..<dim { mean[c] += x[r * dim + c] }
        }
        for c in 0..<dim { mean[c] /= Double(n) }
        var xc = x
        for r in 0..<n {
            for c in 0..<dim { xc[r * dim + c] -= mean[c] }
        }
        let svd = LinearAlgebra.rightSingularVectors(xc, rows: n, cols: dim)
        let kept = min(k, svd.s.count)

        var mse = [Double](repeating: 0, count: n)
        var coeff = [Double](repeating: 0, count: kept)
        var sq = [Double](repeating: 0, count: dim)
        x.withUnsafeBufferPointer { xp in
            xc.withUnsafeBufferPointer { cp in
                svd.vt.withUnsafeBufferPointer { vt in
                    sq.withUnsafeMutableBufferPointer { sqp in
                        for r in 0..<n {
                            let row = cp.baseAddress! + r * dim
                            for j in 0..<kept {
                                let b = vt.baseAddress! + j * dim
                                var dot = 0.0
                                for c in 0..<dim { dot += row[c] * b[c] }
                                coeff[j] = dot
                            }
                            for c in 0..<dim {
                                var proj = 0.0
                                for j in 0..<kept { proj += coeff[j] * vt[j * dim + c] }
                                let d = xp[r * dim + c] - (proj + mean[c])
                                sqp[c] = d * d
                            }
                            mse[r] = NP.pairwise(UnsafePointer(sqp.baseAddress!), dim) / Double(dim)
                        }
                    }
                }
            }
        }

        var hm = [Double](repeating: 0, count: w * h)
        var covered = [Bool](repeating: false, count: w * h)
        var row = 0
        for y in ys {
            for x0 in xs {
                for dy in 0..<patch {
                    for dx in 0..<patch {
                        let i = (y + dy) * w + x0 + dx
                        // Patches overlap when the stride is smaller than the patch.
                        hm[i] += mse[row]
                        covered[i] = true
                    }
                }
                row += 1
            }
        }
        if stride < patch {
            var count = [Double](repeating: 0, count: w * h)
            for y in ys {
                for x0 in xs {
                    for dy in 0..<patch {
                        for dx in 0..<patch { count[(y + dy) * w + x0 + dx] += 1 }
                    }
                }
            }
            for i in 0..<hm.count where covered[i] { hm[i] /= count[i] }
        }
        let scale = NP.percentile(hm, 99) + 1e-9
        for i in 0..<hm.count { hm[i] = NP.clip(hm[i] / scale, 0, 1) }
        return (NP.mean(mse), Plane(width: w, height: h, data: hm))
    }
}
