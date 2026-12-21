import Dispatch

/// Per-file work budget for hunt. A cap that stops work always leaves a named note.
/// Port of `veilscan.hunt.budget`.
public struct HuntLimits: Equatable, Sendable {
    public static let noLimit = Int.max

    public var maxInputBytes = 268_435_456
    public var maxPixels = 64_000_000
    public var maxInflateBytes = 8_388_608
    public var maxTotalInflate = 67_108_864
    public var maxMembers = 256
    public var maxDepth = 3
    public var maxChildren = 32
    public var maxFrames = 16
    public var wallMs = 60_000

    /// Defaults of `configs/hunt.yaml`.
    public init() {}

    /// `--no-budget`. Depth stays finite so a self-nesting file still ends.
    public static var unlimited: HuntLimits {
        var l = HuntLimits()
        l.maxInputBytes = noLimit
        l.maxPixels = noLimit
        l.maxInflateBytes = noLimit
        l.maxTotalInflate = noLimit
        l.maxMembers = noLimit
        l.maxDepth = 8
        l.maxChildren = noLimit
        l.maxFrames = noLimit
        l.wallMs = 0
        return l
    }
}

/// Case limits of `configs/hunt.yaml`.
public struct CaseLimits: Equatable, Sendable {
    public var maxFiles = 2000
    public var maxFileBytes = 268_435_456

    public init() {}
}

public final class HuntBudget: @unchecked Sendable {
    public var limits: HuntLimits
    public private(set) var started: UInt64
    public var inflated = 0
    public var children = 0
    public private(set) var skipped: [(what: String, why: String)] = []
    private var seen = Set<String>()
    /// Cancellation and progress for the run that owns this budget. A cancelled run reads as expired.
    public var control: RunControl = .none

    public init(limits: HuntLimits = HuntLimits()) {
        self.limits = limits
        self.started = DispatchTime.now().uptimeNanoseconds
    }

    /// `HuntBudget.load(wall_ms=..., max_pixels=...)`.
    public static func load(wallMs: Int? = nil, maxPixels: Int? = nil) -> HuntBudget {
        var l = HuntLimits()
        if let wallMs { l.wallMs = wallMs }
        if let maxPixels { l.maxPixels = maxPixels }
        return HuntBudget(limits: l)
    }

    public static func unlimited() -> HuntBudget {
        HuntBudget(limits: .unlimited)
    }

    public var maxInputBytes: Int { limits.maxInputBytes }
    public var maxPixels: Int { limits.maxPixels }
    public var maxInflateBytes: Int { limits.maxInflateBytes }
    public var maxTotalInflate: Int { limits.maxTotalInflate }
    public var maxMembers: Int { limits.maxMembers }
    public var maxDepth: Int { limits.maxDepth }
    public var maxChildren: Int { limits.maxChildren }
    public var maxFrames: Int { limits.maxFrames }
    public var wallMs: Int { limits.wallMs }

    /// Fresh counters for the next file. Limits are kept.
    @discardableResult
    public func restart() -> HuntBudget {
        started = DispatchTime.now().uptimeNanoseconds
        inflated = 0
        children = 0
        skipped = []
        seen = []
        return self
    }

    public func elapsedMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000.0
    }

    public func expired() -> Bool {
        if control.isCancelled() { return true }
        return wallMs > 0 && elapsedMs() >= Double(wallMs)
    }

    public func inflateRoom() -> Int {
        let left = maxTotalInflate == HuntLimits.noLimit ? Int.max : maxTotalInflate - inflated
        return max(0, min(maxInflateBytes, left))
    }

    public func takeInflate(_ n: Int) -> Bool {
        if n > maxInflateBytes { return false }
        if maxTotalInflate != HuntLimits.noLimit && inflated + n > maxTotalInflate { return false }
        inflated += n
        return true
    }

    public func takeChild() -> Bool {
        if children >= maxChildren { return false }
        children += 1
        return true
    }

    /// Record work that a cap stopped. One entry per (what, why).
    public func skip(_ what: String, _ why: String) {
        let key = what + "\u{0}" + why
        if seen.insert(key).inserted {
            skipped.append((what, why))
        }
    }

    public var complete: Bool { skipped.isEmpty }

    public func notes() -> [String] {
        skipped.map { "budget: \($0.what) skipped (\($0.why))" }
    }

    /// Limits as reported in JSON. A lifted cap is null.
    public func limitsJSON() -> JSONObject {
        func cap(_ v: Int) -> JSONValue { v >= HuntLimits.noLimit ? .null : .int(v) }
        var out = JSONObject()
        out["max_input_bytes"] = cap(maxInputBytes)
        out["max_pixels"] = cap(maxPixels)
        out["max_inflate_bytes"] = cap(maxInflateBytes)
        out["max_total_inflate"] = cap(maxTotalInflate)
        out["max_members"] = cap(maxMembers)
        out["max_depth"] = cap(maxDepth)
        out["max_children"] = cap(maxChildren)
        out["max_frames"] = cap(maxFrames)
        out["wall_ms"] = wallMs == 0 ? .null : cap(wallMs)
        return out
    }

    public func toJSON() -> JSONObject {
        var spent = JSONObject()
        spent["wall_ms"] = .double(PyFormat.round(elapsedMs(), 1))
        spent["inflate_bytes"] = .int(inflated)
        spent["children"] = .int(children)
        var out = JSONObject()
        out["limits"] = .object(limitsJSON())
        out["spent"] = .object(spent)
        out["skipped"] = .array(skipped.map { row in
            var o = JSONObject()
            o["what"] = .string(row.what)
            o["why"] = .string(row.why)
            return .object(o)
        })
        return out
    }

    // MARK: - The budget of the hunt in progress

    @TaskLocal private static var active: HuntBudget?

    /// The budget of the hunt in progress, or fresh defaults for a direct module call.
    public static var current: HuntBudget {
        active ?? HuntBudget()
    }

    /// Run `body` with `budget` as the current one. Port of `budget.use`.
    public static func use<T>(_ budget: HuntBudget, _ body: () throws -> T) rethrows -> T {
        try $active.withValue(budget, operation: body)
    }
}

/// zlib inflate under the per-stream and per-file caps. Nil plus a budget note at a cap.
/// Port of `bounded_inflate`.
public func boundedInflate(
    _ data: [UInt8],
    budget: HuntBudget? = nil,
    format: Inflate.Format = .zlib,
    what: String = "compressed stream"
) -> [UInt8]? {
    let b = budget ?? HuntBudget.current
    let room = b.inflateRoom()
    if room <= 0 {
        b.skip(what, "total inflate cap \(b.maxTotalInflate) bytes")
        return nil
    }
    let (out, capped) = inflateCapped(data, limit: room, format: format)
    if capped {
        if room < b.maxInflateBytes {
            b.skip(what, "total inflate cap \(b.maxTotalInflate) bytes")
        } else {
            b.skip(what, "inflate cap \(b.maxInflateBytes) bytes per stream")
        }
        return nil
    }
    guard let out else { return nil }
    b.inflated += out.count
    return out
}
