/// Printable strings from raw bytes (CTF `strings -n 8`). Port of `veilscan.hunt.strings`.
public enum HuntStrings {
    /// A run longer than this is cut into pieces of this size.
    static let piece = 4097

    /// Unique printable ASCII runs of at least `minLen` bytes, in file order.
    ///
    /// The limit is checked at the end of a run, so a long run that was cut into pieces can
    /// return a few more than `limit` entries. Callers rely on order and content, not on the
    /// exact count.
    public static func extractStrings(_ data: [UInt8], minLen: Int = 8, limit: Int = 400) -> [String] {
        let minLen = max(1, minLen)
        var out: [String] = []
        var seen = Set<String>()
        let n = data.count
        var early = false
        data.withUnsafeBufferPointer { buf in
            var i = 0
            while i < n {
                if buf[i] < 0x20 || buf[i] > 0x7E {
                    i += 1
                    continue
                }
                let start = i
                while i < n && buf[i] >= 0x20 && buf[i] <= 0x7E { i += 1 }
                let end = i
                if end - start < minLen { continue }
                var pos = start
                while pos < end {
                    let stop = min(end, pos + piece)
                    if stop - pos >= minLen {
                        let text = String(decoding: UnsafeBufferPointer(rebasing: buf[pos..<stop]), as: UTF8.self)
                        if seen.insert(text).inserted { out.append(text) }
                    }
                    pos += piece
                }
                if end < n && out.count >= limit {
                    early = true
                    return
                }
            }
        }
        if early { return out }
        return out.count > limit ? Array(out[..<limit]) : out
    }
}
