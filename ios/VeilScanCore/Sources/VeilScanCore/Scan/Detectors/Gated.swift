// Heads that need something a device does not have: a diffusion model, a latent seed, or
// a clean reference set. They are listed so reports match the reference, and they skip
// with the reference's wording. Port of the skip paths of `veilscan.detectors.latent`
// and `veilscan.detectors.blackbox`.

public struct TreeRingInversionDetector: Detector {
    public let name = "tree_ring_inversion"
    public let tier = "deep"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        skip("DDIM inversion needs the optional diffusers package (not installed)")
    }
}

public struct GaussianShadingDetector: Detector {
    public let name = "gaussian_shading"
    public let tier = "deep"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        skip("Gaussian Shading is latent-seed watermarking; pixel-only presence is not claimed. No seed recovery.")
    }
}

public struct WMDDetector: Detector {
    public let name = "wmd"
    public let tier = "blackbox"

    public init() {}

    public func analyze(_ image: Raster, context: AnalyzeContext) -> DetectionResult {
        guard let refs = context.referenceImages, !refs.isEmpty else {
            return skip("WMD needs --reference-dir (clean images of similar distribution)")
        }
        // The reference fits a small network against the reference set on the spot.
        // Nothing here trains, so a reference set still ends in a skip.
        return skip("WMD failed: offset learning is not available in this build")
    }
}
