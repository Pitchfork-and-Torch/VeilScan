/// Runs one of the two small convolutional detectors on 128 x 128 windows.
public protocol DeepModelRunner: Sendable {
    /// One logit per window. A window is 3 * 128 * 128 floats in 0...1, planar:
    /// all of R, then all of G, then all of B, each row-major.
    func logits(for windows: [[Float]]) throws -> [Float]
}

/// The deep detectors that are available. A missing model makes its detector skip.
public struct DeepModels: Sendable {
    public var residualCNN: (any DeepModelRunner)?
    public var fsnetLite: (any DeepModelRunner)?

    public init(residualCNN: (any DeepModelRunner)? = nil, fsnetLite: (any DeepModelRunner)? = nil) {
        self.residualCNN = residualCNN
        self.fsnetLite = fsnetLite
    }

    public static let none = DeepModels()

    /// Side of the square window both models take.
    public static let windowSize = 128
}
