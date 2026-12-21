/// A dense Float32 array with a shape, row-major (the last index moves fastest).
public struct Tensor: Equatable, Sendable {
    public var shape: [Int]
    public var data: [Float]

    public init(shape: [Int], data: [Float]) {
        precondition(shape.reduce(1, *) == data.count, "tensor size mismatch")
        self.shape = shape
        self.data = data
    }

    public init(shape: [Int], repeating value: Float = 0) {
        self.shape = shape
        self.data = [Float](repeating: value, count: shape.reduce(1, *))
    }

    /// Number of elements. A tensor with an empty shape is a scalar and holds one.
    public var count: Int { data.count }

    /// The element at a full index, one entry per dimension.
    public subscript(_ index: Int...) -> Float {
        precondition(index.count == shape.count, "tensor index rank mismatch")
        var flat = 0
        for (i, dim) in zip(index, shape) {
            precondition(i >= 0 && i < dim, "tensor index out of range")
            flat = flat * dim + i
        }
        return data[flat]
    }
}
