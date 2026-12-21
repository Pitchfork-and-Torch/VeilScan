/// The detector set and its tier filter. Port of `veilscan.registry`.
public enum DetectorRegistry {
    public struct UnknownTier: Error, CustomStringConvertible, Sendable {
        public var tier: String
        public var description: String { "unknown tier \(tier)" }
    }

    /// Every detector, sorted by name, which is the order they run and report in.
    ///
    /// - Parameters:
    ///   - models: networks for the two deep detectors; a missing one makes its detector skip.
    ///   - checkpointDirectory: where the networks were read from, reported by the deep detectors.
    ///   - jpegQualityProbe: recompression quality of the JPEG error-level detector.
    public static func all(
        models: DeepModels = .none, checkpointDirectory: String = "",
        jpegQualityProbe: Int = VeilConfig.default.jpegQualityProbe
    ) -> [any Detector] {
        var items: [any Detector] = []
        items.append(contentsOf: SpatialDetectors.all)
        items.append(contentsOf: FrequencyDetectors.all)
        // The probe quality comes from the configuration, not from the detector's default.
        items.append(contentsOf: ResidualDetectors.all.filter { !($0 is JpegELADetector) })
        items.append(JpegELADetector(quality: jpegQualityProbe))
        items.append(ResidualCNNDetector(runner: models.residualCNN, checkpointDirectory: checkpointDirectory))
        items.append(FSNetLiteDetector(runner: models.fsnetLite, checkpointDirectory: checkpointDirectory))
        items.append(WMDDetector())
        items.append(FoundationDetector())
        items.append(TreeRingInversionDetector())
        items.append(GaussianShadingDetector())
        return items.sorted { $0.name.unicodeScalars.lexicographicallyPrecedes($1.name.unicodeScalars) }
    }

    /// Port of `registry.select`: keep the named detectors, then those whose tier is at or
    /// below `tier`. "all" keeps every tier.
    public static func select(
        _ items: [any Detector], names: [String]? = nil, tier: String? = nil
    ) throws -> [any Detector] {
        var out = items
        if let names, !names.isEmpty {
            let want = Set(names.map { $0.pyStrip() })
            out = out.filter { want.contains($0.name) }
        }
        if let tier, !tier.isEmpty, tier != "all" {
            guard let index = ScanSchema.tiers.firstIndex(of: tier) else { throw UnknownTier(tier: tier) }
            var allowed = Set(ScanSchema.tiers[...index])
            // The residual tier rides along with the frequency tier.
            if tier == "frequency" { allowed.insert("residual") }
            out = out.filter { allowed.contains($0.tier) }
        }
        return out
    }
}
