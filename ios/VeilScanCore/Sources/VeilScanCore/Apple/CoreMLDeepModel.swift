#if canImport(CoreML)
import CoreML
import Foundation

/// Runs one exported deep detector through Core ML.
///
/// The model is the output of `scripts/export_coreml.py`: input `pixels`
/// (float32, 1 x 3 x 128 x 128, values 0...255), output `logit` (float32, 1 value).
public final class CoreMLDeepModel: DeepModelRunner, @unchecked Sendable {
    public struct Failure: Error, LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    private let model: MLModel
    private let lock = NSLock()

    /// Load a compiled model (`.mlmodelc`).
    ///
    /// The CPU is the default because it computes in single precision; the detector
    /// scores then match the reference to about 1e-5.
    public init(compiledModelAt url: URL, computeUnits: MLComputeUnits = .cpuOnly) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        model = try MLModel(contentsOf: url, configuration: configuration)
    }

    /// Compile a `.mlpackage` and load the result. An app bundle already holds the compiled form.
    public static func compiling(packageAt url: URL, computeUnits: MLComputeUnits = .cpuOnly) async throws
        -> CoreMLDeepModel
    {
        let compiled = try await MLModel.compileModel(at: url)
        return try CoreMLDeepModel(compiledModelAt: compiled, computeUnits: computeUnits)
    }

    public func logits(for windows: [[Float]]) throws -> [Float] {
        let side = DeepModels.windowSize
        let count = 3 * side * side
        var out: [Float] = []
        out.reserveCapacity(windows.count)
        for window in windows {
            guard window.count == count else {
                throw Failure(message: "deep model window has \(window.count) values, expected \(count)")
            }
            let array = try MLMultiArray(
                shape: [1, 3, NSNumber(value: side), NSNumber(value: side)], dataType: .float32)
            array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
                for i in 0..<count {
                    // Whole-number pixel values keep the LSB planes exact.
                    buffer[i] = (window[i] * 255).rounded(.toNearestOrEven)
                }
            }
            let input = try MLDictionaryFeatureProvider(dictionary: ["pixels": MLFeatureValue(multiArray: array)])
            lock.lock()
            let result: MLFeatureProvider
            do {
                result = try model.prediction(from: input)
            } catch {
                lock.unlock()
                throw error
            }
            lock.unlock()
            guard let logit = result.featureValue(for: "logit")?.multiArrayValue, logit.count >= 1 else {
                throw Failure(message: "deep model returned no logit")
            }
            out.append(logit[0].floatValue)
        }
        return out
    }
}

extension DeepModels {
    /// The two detectors from compiled models in `bundle`. A model that is missing or
    /// fails to load is left out, and its detector reports that it was skipped.
    public static func bundled(in bundle: Bundle = .main) -> DeepModels {
        func load(_ name: String) -> (any DeepModelRunner)? {
            guard let url = bundle.url(forResource: name, withExtension: "mlmodelc") else { return nil }
            return try? CoreMLDeepModel(compiledModelAt: url)
        }
        return DeepModels(residualCNN: load("ResidualCNN"), fsnetLite: load("FSNetLite"))
    }
}
#endif
