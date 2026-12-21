/// Reader for `torch.save` state_dict files.
///
/// The file is a zip archive of stored members: `<name>/data.pkl` is a protocol 2 pickle of an
/// `OrderedDict` of tensors, and `<name>/data/<key>` are the raw little-endian storages the
/// pickle refers to by persistent id. Only what a plain state_dict needs is understood. Any other
/// opcode, global, or layout is an error, so no object other than a tensor is ever built.
public struct TorchCheckpoint: Sendable {
    public struct Failure: Error, CustomStringConvertible, Sendable {
        public var message: String

        public init(_ message: String) {
            self.message = message
        }

        public var description: String { message }
    }

    /// Tensor names in file order.
    public var names: [String]
    public var tensors: [String: Tensor]

    public init(_ file: [UInt8]) throws {
        let archive = try StoredZip(file)
        guard let pickleName = archive.names.first(where: { $0 == "data.pkl" || $0.hasSuffix("/data.pkl") }) else {
            throw Failure("checkpoint: no data.pkl member")
        }
        let prefix = String(pickleName.dropLast("data.pkl".count))
        if archive.contains(prefix + "byteorder") {
            let order = try archive.read(prefix + "byteorder")
            if order != Array("little".utf8) {
                throw Failure("checkpoint: byte order \(order.utf8Lossy()) is not supported")
            }
        }
        var machine = PickleMachine(
            pickle: try archive.read(pickleName), archive: archive, storagePrefix: prefix + "data/")
        let entries = try machine.run()
        var names: [String] = []
        var tensors: [String: Tensor] = [:]
        for (name, tensor) in entries {
            if tensors.updateValue(tensor, forKey: name) != nil {
                throw Failure("checkpoint: tensor \(name) appears twice")
            }
            names.append(name)
        }
        self.names = names
        self.tensors = tensors
    }

    /// The tensors of a state_dict file by name. Integer storages are converted to Float32.
    public static func stateDict(_ file: [UInt8]) throws -> [String: Tensor] {
        try TorchCheckpoint(file).tensors
    }

    /// Largest tensor a state_dict may describe. A stride of zero can expand a small storage, so
    /// the element count is bounded before anything is allocated.
    static let maxTensorElements = 1 << 24
}

// MARK: - Zip container

/// Central-directory reader for archives whose members are stored without compression.
private struct StoredZip {
    struct Member {
        var method: Int
        var flags: Int
        var crc: UInt32
        var size: Int
        var localOffset: Int
    }

    let file: [UInt8]
    private(set) var names: [String] = []
    private var members: [String: Member] = [:]

    init(_ file: [UInt8]) throws {
        self.file = file
        let end = file.rfind([0x50, 0x4B, 0x05, 0x06], from: max(0, file.count - 65_557))
        guard end >= 0, end + 22 <= file.count else {
            throw TorchCheckpoint.Failure("checkpoint: not a zip archive")
        }
        var total = file.u16le(end + 10)
        var directorySize = file.u32le(end + 12)
        var directoryOffset = file.u32le(end + 16)
        if total == 0xFFFF || directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF {
            // The real counts live in the zip64 end record, reached through its locator.
            let locator = end - 20
            guard locator >= 0, file.hasBytes([0x50, 0x4B, 0x06, 0x07], at: locator),
                let record = Self.u64(file, locator + 8), record <= file.count - 56,
                file.hasBytes([0x50, 0x4B, 0x06, 0x06], at: record),
                let t = Self.u64(file, record + 32), let s = Self.u64(file, record + 40),
                let o = Self.u64(file, record + 48)
            else {
                throw TorchCheckpoint.Failure("checkpoint: damaged zip64 end record")
            }
            total = t
            directorySize = s
            directoryOffset = o
        }
        guard directoryOffset <= file.count, directorySize <= file.count - directoryOffset else {
            throw TorchCheckpoint.Failure("checkpoint: zip directory out of range")
        }
        var at = directoryOffset
        let limit = directoryOffset + directorySize
        for _ in 0..<total {
            guard at + 46 <= limit, file.hasBytes([0x50, 0x4B, 0x01, 0x02], at: at) else {
                throw TorchCheckpoint.Failure("checkpoint: damaged zip directory entry")
            }
            let nameLength = file.u16le(at + 28)
            let extraLength = file.u16le(at + 30)
            let commentLength = file.u16le(at + 32)
            guard at + 46 + nameLength + extraLength + commentLength <= limit else {
                throw TorchCheckpoint.Failure("checkpoint: damaged zip directory entry")
            }
            guard let name = file.slice(at + 46, at + 46 + nameLength).utf8String() else {
                throw TorchCheckpoint.Failure("checkpoint: zip member name is not UTF-8")
            }
            let packed = file.u32le(at + 20)
            let size = file.u32le(at + 24)
            let offset = file.u32le(at + 42)
            if packed == 0xFFFF_FFFF || size == 0xFFFF_FFFF || offset == 0xFFFF_FFFF {
                throw TorchCheckpoint.Failure("checkpoint: zip64 member \(name) is not supported")
            }
            if packed != size {
                throw TorchCheckpoint.Failure("checkpoint: zip member \(name) is not stored")
            }
            if members[name] != nil {
                throw TorchCheckpoint.Failure("checkpoint: zip member \(name) appears twice")
            }
            members[name] = Member(
                method: file.u16le(at + 10), flags: file.u16le(at + 8),
                crc: UInt32(truncatingIfNeeded: file.u32le(at + 16)), size: size, localOffset: offset)
            names.append(name)
            at += 46 + nameLength + extraLength + commentLength
        }
    }

    private static func u64(_ file: [UInt8], _ at: Int) -> Int? {
        guard at >= 0, at + 8 <= file.count else { return nil }
        let high = file.u32le(at + 4)
        if high > 0x7FFF_FFFF { return nil }
        return (high << 32) | file.u32le(at)
    }

    func contains(_ name: String) -> Bool {
        members[name] != nil
    }

    /// Byte range of a member's data inside `file`.
    func range(_ name: String) throws -> Range<Int> {
        guard let member = members[name] else {
            throw TorchCheckpoint.Failure("checkpoint: no member \(name)")
        }
        if member.method != 0 {
            throw TorchCheckpoint.Failure("checkpoint: member \(name) uses compression method \(member.method)")
        }
        if member.flags & 1 != 0 {
            throw TorchCheckpoint.Failure("checkpoint: member \(name) is encrypted")
        }
        let local = member.localOffset
        guard local + 30 <= file.count, file.hasBytes([0x50, 0x4B, 0x03, 0x04], at: local) else {
            throw TorchCheckpoint.Failure("checkpoint: damaged local header of \(name)")
        }
        // The writer leaves the sizes of the local header at zero, so only its lengths are used.
        let start = local + 30 + file.u16le(local + 26) + file.u16le(local + 28)
        guard start <= file.count, member.size <= file.count - start else {
            throw TorchCheckpoint.Failure("checkpoint: member \(name) runs past the end of the file")
        }
        let crc = file.withUnsafeBufferPointer { buffer in
            CRC32.checksum(UnsafeBufferPointer(rebasing: buffer[start..<start + member.size]))
        }
        if crc != member.crc {
            throw TorchCheckpoint.Failure("checkpoint: member \(name) fails its CRC")
        }
        return start..<start + member.size
    }

    func read(_ name: String) throws -> [UInt8] {
        Array(file[try range(name)])
    }
}

// MARK: - Pickle

private enum StorageKind {
    case float32
    case int64

    var elementSize: Int { self == .float32 ? 4 : 8 }
}

private struct StorageReference {
    var kind: StorageKind
    var key: String
    var count: Int
}

/// Dicts are shared through the memo and filled after they are stored there.
private final class PickleDict {
    let ordered: Bool
    private(set) var entries: [(key: String, value: PickleValue)] = []
    private var positions: [String: Int] = [:]

    init(ordered: Bool) {
        self.ordered = ordered
    }

    func set(_ key: String, _ value: PickleValue) {
        if let existing = positions[key] {
            entries[existing].value = value
        } else {
            positions[key] = entries.count
            entries.append((key, value))
        }
    }
}

private indirect enum PickleValue {
    case mark
    case int(Int)
    case bool(Bool)
    case string(String)
    case tuple([PickleValue])
    case dict(PickleDict)
    case global(String)
    case storage(StorageReference)
    case tensor(Tensor)

    var kindName: String {
        switch self {
        case .mark: return "mark"
        case .int: return "int"
        case .bool: return "bool"
        case .string: return "str"
        case .tuple: return "tuple"
        case .dict: return "dict"
        case .global(let name): return "global \(name)"
        case .storage: return "storage"
        case .tensor: return "tensor"
        }
    }
}

/// Interpreter for the pickle opcodes a state_dict uses. Everything else is rejected.
private struct PickleMachine {
    static let orderedDict = "collections OrderedDict"
    static let rebuildTensor = "torch._utils _rebuild_tensor_v2"
    static let floatStorage = "torch FloatStorage"
    static let longStorage = "torch LongStorage"
    static let knownGlobals: Set<String> = [orderedDict, rebuildTensor, floatStorage, longStorage]

    let pickle: [UInt8]
    let archive: StoredZip
    let storagePrefix: String
    var position = 0
    var stack: [PickleValue] = []
    var memo: [Int: PickleValue] = [:]
    var storages: [String: [Float]] = [:]

    init(pickle: [UInt8], archive: StoredZip, storagePrefix: String) {
        self.pickle = pickle
        self.archive = archive
        self.storagePrefix = storagePrefix
    }

    private func failure(_ message: String) -> TorchCheckpoint.Failure {
        TorchCheckpoint.Failure("checkpoint pickle: \(message) at byte \(position)")
    }

    private mutating func take(_ count: Int) throws -> Int {
        guard count >= 0, count <= pickle.count - position else { throw failure("truncated") }
        let start = position
        position += count
        return start
    }

    private mutating func line() throws -> String {
        let end = pickle.find([0x0A], from: position)
        guard end >= 0, let text = pickle.slice(position, end).utf8String() else {
            throw failure("unterminated name")
        }
        position = end + 1
        return text
    }

    private mutating func pop() throws -> PickleValue {
        guard let value = stack.popLast() else { throw failure("stack underflow") }
        if case .mark = value { throw failure("unexpected mark") }
        return value
    }

    private mutating func popToMark() throws -> [PickleValue] {
        var items: [PickleValue] = []
        while let value = stack.popLast() {
            if case .mark = value {
                items.reverse()
                return items
            }
            items.append(value)
        }
        throw failure("no mark on the stack")
    }

    private mutating func push(_ value: PickleValue) throws {
        if stack.count >= 1 << 16 { throw failure("stack too deep") }
        stack.append(value)
    }

    private func setItem(_ dict: PickleValue, _ key: PickleValue, _ value: PickleValue) throws {
        guard case .dict(let target) = dict else { throw failure("item set on \(dict.kindName)") }
        guard case .string(let name) = key else { throw failure("dict key is \(key.kindName)") }
        target.set(name, value)
    }

    mutating func run() throws -> [(String, Tensor)] {
        while true {
            let opcode = pickle[try take(1)]
            switch opcode {
            case 0x80:  // PROTO
                let version = pickle[try take(1)]
                if version != 2 { throw failure("protocol \(version) is not supported") }
            case 0x63:  // GLOBAL
                let module = try line()
                let name = "\(module) \(try line())"
                if !Self.knownGlobals.contains(name) { throw failure("global \(name) is not allowed") }
                try push(.global(name))
            case 0x71:  // BINPUT
                let index = Int(pickle[try take(1)])
                guard let top = stack.last else { throw failure("stack underflow") }
                memo[index] = top
            case 0x72:  // LONG_BINPUT
                let index = pickle.u32le(try take(4))
                guard let top = stack.last else { throw failure("stack underflow") }
                memo[index] = top
            case 0x68:  // BINGET
                let index = Int(pickle[try take(1)])
                guard let value = memo[index] else { throw failure("memo \(index) is empty") }
                try push(value)
            case 0x6A:  // LONG_BINGET
                let index = pickle.u32le(try take(4))
                guard let value = memo[index] else { throw failure("memo \(index) is empty") }
                try push(value)
            case 0x28:  // MARK
                try push(.mark)
            case 0x29:  // EMPTY_TUPLE
                try push(.tuple([]))
            case 0x74:  // TUPLE
                try push(.tuple(try popToMark()))
            case 0x85:  // TUPLE1
                try push(.tuple([try pop()]))
            case 0x86:  // TUPLE2
                let second = try pop()
                try push(.tuple([try pop(), second]))
            case 0x58:  // BINUNICODE
                let length = pickle.u32le(try take(4))
                let start = try take(length)
                guard let text = pickle.slice(start, start + length).utf8String() else {
                    throw failure("string is not UTF-8")
                }
                try push(.string(text))
            case 0x4A:  // BININT
                try push(.int(Int(Int32(truncatingIfNeeded: pickle.u32le(try take(4))))))
            case 0x4B:  // BININT1
                try push(.int(Int(pickle[try take(1)])))
            case 0x4D:  // BININT2
                try push(.int(pickle.u16le(try take(2))))
            case 0x89:  // NEWFALSE
                try push(.bool(false))
            case 0x7D:  // EMPTY_DICT
                try push(.dict(PickleDict(ordered: false)))
            case 0x73:  // SETITEM
                let value = try pop()
                let key = try pop()
                guard let dict = stack.last else { throw failure("stack underflow") }
                try setItem(dict, key, value)
            case 0x75:  // SETITEMS
                let items = try popToMark()
                guard let dict = stack.last, items.count % 2 == 0 else { throw failure("uneven item list") }
                var i = 0
                while i < items.count {
                    try setItem(dict, items[i], items[i + 1])
                    i += 2
                }
            case 0x51:  // BINPERSID
                try push(.storage(try storageReference(try pop())))
            case 0x52:  // REDUCE
                let arguments = try pop()
                let callable = try pop()
                try push(try reduce(callable, arguments))
            case 0x62:  // BUILD
                let state = try pop()
                // A state_dict carries its module version table as the `_metadata` attribute of
                // the dict. It is an attribute, not an entry, and holds no tensors.
                guard case .dict(let target)? = stack.last, target.ordered,
                    case .dict(let attributes) = state,
                    attributes.entries.allSatisfy({ $0.key == "_metadata" })
                else {
                    throw failure("unsupported object state")
                }
            case 0x2E:  // STOP
                let result = try pop()
                guard stack.isEmpty, case .dict(let dict) = result, dict.ordered else {
                    throw failure("the pickle is not a single state_dict")
                }
                var entries: [(String, Tensor)] = []
                for (name, value) in dict.entries {
                    guard case .tensor(let tensor) = value else {
                        throw failure("entry \(name) is \(value.kindName), not a tensor")
                    }
                    entries.append((name, tensor))
                }
                return entries
            default:
                position -= 1
                throw failure("opcode 0x" + [opcode].hexString() + " is not supported")
            }
        }
    }

    private func storageReference(_ id: PickleValue) throws -> StorageReference {
        guard case .tuple(let parts) = id, parts.count == 5,
            case .string("storage") = parts[0],
            case .global(let type) = parts[1],
            case .string(let key) = parts[2],
            case .string = parts[3],
            case .int(let count) = parts[4], count >= 0
        else {
            throw failure("unsupported persistent id")
        }
        switch type {
        case Self.floatStorage: return StorageReference(kind: .float32, key: key, count: count)
        case Self.longStorage: return StorageReference(kind: .int64, key: key, count: count)
        default: throw failure("\(type) is not a storage type")
        }
    }

    private mutating func reduce(_ callable: PickleValue, _ arguments: PickleValue) throws -> PickleValue {
        guard case .global(let name) = callable, case .tuple(let args) = arguments else {
            throw failure("call of \(callable.kindName)")
        }
        switch name {
        case Self.orderedDict:
            if !args.isEmpty { throw failure("OrderedDict with arguments") }
            return .dict(PickleDict(ordered: true))
        case Self.rebuildTensor:
            guard args.count == 6,
                case .storage(let reference) = args[0],
                case .int(let offset) = args[1],
                case .tuple(let sizeValues) = args[2],
                case .tuple(let strideValues) = args[3],
                case .bool = args[4],
                case .dict(let hooks) = args[5], hooks.entries.isEmpty
            else {
                throw failure("unsupported tensor record")
            }
            var shape: [Int] = []
            var strides: [Int] = []
            for value in sizeValues {
                guard case .int(let n) = value, n >= 0 else { throw failure("bad tensor size") }
                shape.append(n)
            }
            for value in strideValues {
                guard case .int(let n) = value, n >= 0 else { throw failure("bad tensor stride") }
                strides.append(n)
            }
            return .tensor(try tensor(reference, offset: offset, shape: shape, strides: strides))
        default:
            throw failure("\(name) is not callable")
        }
    }

    private mutating func storage(_ reference: StorageReference) throws -> [Float] {
        if let cached = storages[reference.key] { return cached }
        let range = try archive.range(storagePrefix + reference.key)
        guard reference.count <= range.count / reference.kind.elementSize,
            range.count == reference.count * reference.kind.elementSize
        else {
            throw failure("storage \(reference.key) has \(range.count) bytes for \(reference.count) elements")
        }
        var values = [Float](repeating: 0, count: reference.count)
        let kind = reference.kind
        archive.file.withUnsafeBufferPointer { bytes in
            var at = range.lowerBound
            for i in 0..<values.count {
                let low =
                    UInt32(bytes[at]) | (UInt32(bytes[at + 1]) << 8) | (UInt32(bytes[at + 2]) << 16)
                    | (UInt32(bytes[at + 3]) << 24)
                if kind == .float32 {
                    values[i] = Float(bitPattern: low)
                    at += 4
                } else {
                    let high =
                        UInt32(bytes[at + 4]) | (UInt32(bytes[at + 5]) << 8) | (UInt32(bytes[at + 6]) << 16)
                        | (UInt32(bytes[at + 7]) << 24)
                    values[i] = Float(Int64(bitPattern: (UInt64(high) << 32) | UInt64(low)))
                    at += 8
                }
            }
        }
        storages[reference.key] = values
        return values
    }

    private mutating func tensor(
        _ reference: StorageReference, offset: Int, shape: [Int], strides: [Int]
    ) throws -> Tensor {
        guard shape.count == strides.count, offset >= 0 else { throw failure("bad tensor layout") }
        var count = 1
        for n in shape {
            let (product, overflow) = count.multipliedReportingOverflow(by: n)
            if overflow || product > TorchCheckpoint.maxTensorElements { throw failure("tensor is too large") }
            count = product
        }
        if count == 0 { return Tensor(shape: shape, data: []) }
        var last = offset
        for (n, stride) in zip(shape, strides) {
            let (span, overflow) = (n - 1).multipliedReportingOverflow(by: stride)
            if overflow || span > reference.count { throw failure("tensor reaches past its storage") }
            last += span
        }
        if last >= reference.count { throw failure("tensor reaches past its storage") }
        let values = try storage(reference)

        var contiguous = true
        var expected = 1
        for axis in stride(from: shape.count - 1, through: 0, by: -1) {
            if shape[axis] != 1 && strides[axis] != expected { contiguous = false }
            expected *= shape[axis]
        }
        if contiguous {
            return Tensor(shape: shape, data: Array(values[offset..<offset + count]))
        }
        var data = [Float](repeating: 0, count: count)
        var index = [Int](repeating: 0, count: shape.count)
        var source = offset
        for flat in 0..<count {
            data[flat] = values[source]
            var axis = shape.count - 1
            while axis >= 0 {
                index[axis] += 1
                source += strides[axis]
                if index[axis] < shape[axis] { break }
                source -= strides[axis] * shape[axis]
                index[axis] = 0
                axis -= 1
            }
        }
        return Tensor(shape: shape, data: data)
    }
}
