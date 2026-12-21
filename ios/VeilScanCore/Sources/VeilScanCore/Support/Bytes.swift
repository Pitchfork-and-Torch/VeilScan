import Foundation

/// Raw file bytes. The engine works on `[UInt8]` so that indexing stays cheap on every platform.
public typealias Bytes = [UInt8]

extension Array where Element == UInt8 {
    public init(ascii: String) {
        self = Array(ascii.utf8)
    }

    @inlinable
    public func u16be(_ i: Int) -> Int {
        (Int(self[i]) << 8) | Int(self[i + 1])
    }

    @inlinable
    public func u16le(_ i: Int) -> Int {
        Int(self[i]) | (Int(self[i + 1]) << 8)
    }

    @inlinable
    public func u32be(_ i: Int) -> Int {
        (Int(self[i]) << 24) | (Int(self[i + 1]) << 16) | (Int(self[i + 2]) << 8) | Int(self[i + 3])
    }

    @inlinable
    public func u32le(_ i: Int) -> Int {
        Int(self[i]) | (Int(self[i + 1]) << 8) | (Int(self[i + 2]) << 16) | (Int(self[i + 3]) << 24)
    }

    /// Python `data[a:b]` with clamping. Negative bounds are not supported.
    @inlinable
    public func slice(_ from: Int, _ to: Int? = nil) -> [UInt8] {
        let lo = Swift.min(Swift.max(0, from), count)
        let hi = Swift.min(Swift.max(lo, to ?? count), count)
        return Array(self[lo..<hi])
    }

    /// True when `needle` sits at `offset`.
    @inlinable
    public func hasBytes(_ needle: [UInt8], at offset: Int) -> Bool {
        let n = needle.count
        if offset < 0 || offset + n > count { return false }
        var i = 0
        while i < n {
            if self[offset + i] != needle[i] { return false }
            i += 1
        }
        return true
    }

    @inlinable
    public func starts(withBytes needle: [UInt8]) -> Bool {
        hasBytes(needle, at: 0)
    }

    /// Python `bytes.find(needle, start, end)`. Returns -1 when absent.
    public func find(_ needle: [UInt8], from start: Int = 0, to end: Int? = nil) -> Int {
        let n = needle.count
        let limit = Swift.min(end ?? count, count)
        let begin = Swift.max(0, start)
        if n == 0 { return begin <= limit ? begin : -1 }
        if limit - begin < n { return -1 }
        let first = needle[0]
        return self.withUnsafeBufferPointer { hay -> Int in
            needle.withUnsafeBufferPointer { pat -> Int in
                var i = begin
                let last = limit - n
                while i <= last {
                    if hay[i] == first {
                        var j = 1
                        while j < n && hay[i + j] == pat[j] { j += 1 }
                        if j == n { return i }
                    }
                    i += 1
                }
                return -1
            }
        }
    }

    /// Python `bytes.rfind(needle)`. Returns -1 when absent.
    public func rfind(_ needle: [UInt8], from start: Int = 0, to end: Int? = nil) -> Int {
        let n = needle.count
        let limit = Swift.min(end ?? count, count)
        let begin = Swift.max(0, start)
        if n == 0 { return limit }
        if limit - begin < n { return -1 }
        var i = limit - n
        while i >= begin {
            if hasBytes(needle, at: i) { return i }
            i -= 1
        }
        return -1
    }

    public func contains(bytes needle: [UInt8]) -> Bool {
        find(needle) >= 0
    }

    /// Python `bytes.lower()`: ASCII only.
    public func asciiLowercased() -> [UInt8] {
        map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 }
    }

    /// Python `bytes.upper()`: ASCII only.
    public func asciiUppercased() -> [UInt8] {
        map { $0 >= 0x61 && $0 <= 0x7A ? $0 - 32 : $0 }
    }

    /// Python `bytes.decode("latin-1")`.
    public func latin1String() -> String {
        var s = String.UnicodeScalarView()
        s.reserveCapacity(count)
        for b in self { s.append(Unicode.Scalar(b)) }
        return String(s)
    }

    /// Python `bytes.decode("utf-8")`. Nil when the bytes are not valid UTF-8.
    public func utf8String() -> String? {
        String(validating: self, as: UTF8.self)
    }

    /// Python `bytes.decode("utf-8", "replace")`.
    public func utf8Lossy() -> String {
        String(decoding: self, as: UTF8.self)
    }

    /// Python `bytes.decode("ascii")`. Nil when any byte is above 0x7F.
    public func asciiString() -> String? {
        for b in self where b >= 0x80 { return nil }
        return String(decoding: self, as: UTF8.self)
    }

    public func hexString() -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(count * 2)
        for b in self {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 15)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

extension String {
    /// Python `str.encode("latin-1")`. Nil when a scalar is above U+00FF.
    public func latin1Bytes() -> [UInt8]? {
        var out = [UInt8]()
        out.reserveCapacity(unicodeScalars.count)
        for u in unicodeScalars {
            if u.value > 0xFF { return nil }
            out.append(UInt8(u.value))
        }
        return out
    }
}

extension Data {
    public var bytes: [UInt8] { [UInt8](self) }
}
