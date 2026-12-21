/// Hunt pass registry. A pass reads one carrier feature and reports through the context.
///
/// Passes run in `order`. The order of the v2 pipeline is kept: container text, carve, strings,
/// raw flag harvest, the per-kind extractors, then pixels. Port of `veilscan.hunt.passes`.
public struct HuntPass {
    /// Kind set of a pass that runs on every file.
    public static let any: Set<String> = ["*"]

    public let name: String
    public let kinds: Set<String>
    public let order: Int
    /// Reads decoded pixels only, so it can run on a frame.
    public let pixel: Bool
    public let run: (HuntContext) -> Void

    public init(
        name: String, kinds: Set<String>, order: Int, pixel: Bool = false, run: @escaping (HuntContext) -> Void
    ) {
        self.name = name
        self.kinds = kinds
        self.order = order
        self.pixel = pixel
        self.run = run
    }

    public func wants(_ kind: String) -> Bool {
        kinds.contains("*") || kinds.contains(kind)
    }
}

public enum HuntPasses {
    /// All passes sorted by (order, name).
    public static let registered: [HuntPass] = {
        let all = CorePasses.all + ExtractPasses.all + StructurePasses.all + PixelPasses.all
        var names = Set<String>()
        for pass in all {
            precondition(names.insert(pass.name).inserted, "duplicate hunt pass \(pass.name)")
        }
        return all.sorted { a, b in a.order != b.order ? a.order < b.order : a.name < b.name }
    }()

    public static func passes(for kind: String) -> [HuntPass] {
        registered.filter { $0.wants(kind) }
    }
}
