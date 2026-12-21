// Port of `veilscan.decode.layouts`.

/// One sequential LSB walk: which samples, which bit, and the bit order inside a byte.
public struct LSBLayout: Equatable, Sendable {
    public var id: String
    /// "r", "g", "b", "rgb" (pixel R,G,B), or "rgb-planar" (all R, then G, then B).
    public var walk: String
    public var bit: Int
    public var msbFirst: Bool

    public init(id: String, walk: String, bit: Int, msbFirst: Bool) {
        self.id = id
        self.walk = walk
        self.bit = bit
        self.msbFirst = msbFirst
    }
}

/// LSB layout table and the acceptance limits. The order and ids are part of the decode contract.
public enum Layouts {
    public static let all: [LSBLayout] = [
        LSBLayout(id: "r-bit0-msb", walk: "r", bit: 0, msbFirst: true),
        LSBLayout(id: "r-bit0-lsb", walk: "r", bit: 0, msbFirst: false),
        LSBLayout(id: "g-bit0-msb", walk: "g", bit: 0, msbFirst: true),
        LSBLayout(id: "g-bit0-lsb", walk: "g", bit: 0, msbFirst: false),
        LSBLayout(id: "b-bit0-msb", walk: "b", bit: 0, msbFirst: true),
        LSBLayout(id: "b-bit0-lsb", walk: "b", bit: 0, msbFirst: false),
        LSBLayout(id: "rgb-bit0-msb", walk: "rgb", bit: 0, msbFirst: true),
        LSBLayout(id: "rgb-bit0-lsb", walk: "rgb", bit: 0, msbFirst: false),
        LSBLayout(id: "rgb-planar-bit0-msb", walk: "rgb-planar", bit: 0, msbFirst: true),
        LSBLayout(id: "rgb-planar-bit0-lsb", walk: "rgb-planar", bit: 0, msbFirst: false),
        LSBLayout(id: "r-bit1-msb", walk: "r", bit: 1, msbFirst: true),
        LSBLayout(id: "r-bit1-lsb", walk: "r", bit: 1, msbFirst: false),
    ]

    public static let acceptScore = 0.85
    public static let maxMessageBytes = 4096
    public static let minFramedChars = 6
    public static let minUnframedChars = 8
    public static let defaultLayoutID = "r-bit0-msb"

    /// The layout with this id, or nil when the id is not in the table.
    public static func layout(id: String) -> LSBLayout? {
        all.first { $0.id == id }
    }
}
