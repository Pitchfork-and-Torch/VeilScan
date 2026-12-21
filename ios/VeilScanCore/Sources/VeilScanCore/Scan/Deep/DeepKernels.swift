import Foundation

// Float32 building blocks for the reference networks. Feature maps are planar:
// channel, then row, then column.

/// Zero-filled Float32 scratch memory that lives as long as its owner.
final class FloatBuffer {
    let pointer: UnsafeMutablePointer<Float>
    let count: Int

    init(count: Int) {
        self.count = max(count, 1)
        pointer = .allocate(capacity: self.count)
        pointer.initialize(repeating: 0, count: self.count)
    }

    deinit {
        pointer.deallocate()
    }

    func array(_ range: Range<Int>) -> [Float] {
        Array(UnsafeBufferPointer(start: pointer + range.lowerBound, count: range.count))
    }
}

/// `accumulator[i] += w0 * c0[i] + w1 * c1[i] + w2 * c2[i] + w3 * c3[i]`, added left to right.
@inline(__always)
func accumulate4(
    _ accumulator: UnsafeMutablePointer<Float>, _ count: Int,
    _ c0: UnsafePointer<Float>, _ c1: UnsafePointer<Float>, _ c2: UnsafePointer<Float>, _ c3: UnsafePointer<Float>,
    _ w0: Float, _ w1: Float, _ w2: Float, _ w3: Float
) {
    for i in 0..<count {
        accumulator[i] = accumulator[i] + w0 * c0[i] + w1 * c1[i] + w2 * c2[i] + w3 * c3[i]
    }
}

@inline(__always)
func accumulate1(
    _ accumulator: UnsafeMutablePointer<Float>, _ count: Int, _ c0: UnsafePointer<Float>, _ w0: Float
) {
    for i in 0..<count {
        accumulator[i] = accumulator[i] + w0 * c0[i]
    }
}

/// Eval-mode `BatchNorm2d` as a per-channel scale and shift.
struct ChannelAffine {
    var scale: [Double]
    var shift: [Double]

    /// `(x - mean) / sqrt(var + eps) * weight + bias` with PyTorch's default eps.
    init(weight: Tensor, bias: Tensor, mean: Tensor, variance: Tensor, eps: Double = 1e-5) {
        scale = []
        shift = []
        for c in 0..<weight.count {
            let s = Double(weight.data[c]) / (Double(variance.data[c]) + eps).squareRoot()
            scale.append(s)
            shift.append(Double(bias.data[c]) - Double(mean.data[c]) * s)
        }
    }
}

/// A square-kernel convolution with zero padding, followed by a per-channel affine map and a
/// leaky ReLU. The affine map is folded into the weights and bias once, when the layer is built.
///
/// The input is first copied into zero-padded planes, one per stride phase, so that every kernel
/// tap of every output position is a fixed offset into one contiguous run. A block of output rows
/// is then a sum of scaled, shifted runs, which the compiler turns into vector code. The runs are
/// as wide as a padded row, and the few positions past the output width are computed and dropped.
struct ConvLayer: Sendable {
    let inChannels: Int
    let outChannels: Int
    let kernel: Int
    let stride: Int
    let padding: Int
    let inHeight: Int
    let inWidth: Int
    let outHeight: Int
    let outWidth: Int
    let negativeSlope: Float

    /// Row length and size of one padded phase plane.
    let rowLength: Int
    let planeSize: Int
    /// Kernel taps per output channel: `inChannels * kernel * kernel`.
    let taps: Int
    /// Offset of each tap's run for output position zero.
    let tapOffsets: [Int]
    let weights: [Float]
    let bias: [Float]
    let blockRows: Int

    var preparedCount: Int { inChannels * stride * stride * planeSize }
    var outputCount: Int { outChannels * outHeight * outWidth }
    var accumulatorCount: Int { blockRows * rowLength }

    init(
        weight: Tensor, bias: Tensor?, affine: ChannelAffine?, stride: Int, padding: Int,
        inHeight: Int, inWidth: Int, negativeSlope: Float
    ) {
        precondition(weight.shape.count == 4 && weight.shape[2] == weight.shape[3], "square kernels only")
        outChannels = weight.shape[0]
        inChannels = weight.shape[1]
        kernel = weight.shape[2]
        self.stride = stride
        self.padding = padding
        self.inHeight = inHeight
        self.inWidth = inWidth
        self.negativeSlope = negativeSlope
        outHeight = (inHeight + 2 * padding - kernel) / stride + 1
        outWidth = (inWidth + 2 * padding - kernel) / stride + 1
        rowLength = (inWidth + 2 * padding + stride - 1) / stride
        let planeRows = (inHeight + 2 * padding + stride - 1) / stride
        planeSize = planeRows * rowLength
        taps = inChannels * kernel * kernel

        var offsets: [Int] = []
        offsets.reserveCapacity(taps)
        for c in 0..<inChannels {
            for ky in 0..<kernel {
                for kx in 0..<kernel {
                    let plane = c * stride * stride + (ky % stride) * stride + kx % stride
                    offsets.append(plane * planeSize + (ky / stride) * rowLength + kx / stride)
                }
            }
        }
        tapOffsets = offsets

        var folded = [Float](repeating: 0, count: outChannels * taps)
        var foldedBias = [Float](repeating: 0, count: outChannels)
        for o in 0..<outChannels {
            let scale = affine?.scale[o] ?? 1
            let shift = affine?.shift[o] ?? 0
            for k in 0..<taps {
                folded[o * taps + k] = Float(Double(weight.data[o * taps + k]) * scale)
            }
            foldedBias[o] = Float(Double(bias?.data[o] ?? 0) * scale + shift)
        }
        weights = folded
        self.bias = foldedBias

        // A block of rows keeps the runs it reads, and the sums it writes, inside the near caches.
        blockRows = max(1, min(outHeight, ConvLayer.blockPositions / rowLength))
    }

    static let blockPositions = 512

    /// Copy a planar input into the padded phase planes. The border is never written, so a buffer
    /// that started as zeros stays valid for every later input of the same layer.
    func prepare(input: UnsafePointer<Float>, into prepared: UnsafeMutablePointer<Float>) {
        let s = stride
        for c in 0..<inChannels {
            for y in 0..<inHeight {
                let source = input + (c * inHeight + y) * inWidth
                let py = y + padding
                let rowStart = (py / s) * rowLength
                if s == 1 {
                    (prepared + c * planeSize + rowStart + padding).update(from: source, count: inWidth)
                    continue
                }
                for phase in 0..<s {
                    let first = ((phase - padding) % s + s) % s
                    if first >= inWidth { continue }
                    let plane = c * s * s + (py % s) * s + phase
                    let target = prepared + plane * planeSize + rowStart + (first + padding) / s
                    let count = (inWidth - first + s - 1) / s
                    for j in 0..<count {
                        target[j] = source[first + j * s]
                    }
                }
            }
        }
    }

    /// Convolve the prepared planes. `accumulator` needs `accumulatorCount` floats.
    func run(
        prepared: UnsafePointer<Float>, accumulator: UnsafeMutablePointer<Float>,
        output: UnsafeMutablePointer<Float>
    ) {
        let taps = self.taps
        let rowLength = self.rowLength
        let outWidth = self.outWidth
        let slope = negativeSlope
        weights.withUnsafeBufferPointer { weightBuffer in
            tapOffsets.withUnsafeBufferPointer { offsets in
                var y0 = 0
                while y0 < outHeight {
                    let rows = min(blockRows, outHeight - y0)
                    let count = (rows - 1) * rowLength + outWidth
                    let base = prepared + y0 * rowLength
                    for o in 0..<outChannels {
                        let w = weightBuffer.baseAddress! + o * taps
                        let b = bias[o]
                        for i in 0..<count {
                            accumulator[i] = b
                        }
                        var k = 0
                        while k + 4 <= taps {
                            accumulate4(
                                accumulator, count,
                                base + offsets[k], base + offsets[k + 1], base + offsets[k + 2],
                                base + offsets[k + 3],
                                w[k], w[k + 1], w[k + 2], w[k + 3])
                            k += 4
                        }
                        while k < taps {
                            accumulate1(accumulator, count, base + offsets[k], w[k])
                            k += 1
                        }
                        let target = output + (o * outHeight + y0) * outWidth
                        for r in 0..<rows {
                            let from = UnsafePointer(accumulator) + r * rowLength
                            let to = target + r * outWidth
                            for x in 0..<outWidth {
                                let v = from[x]
                                to[x] = v > 0 ? v : v * slope
                            }
                        }
                    }
                    y0 += rows
                }
            }
        }
    }
}

enum DeepKernels {
    /// `AvgPool2d(2)` on planar maps with even sides.
    static func averagePool2(
        _ input: UnsafePointer<Float>, channels: Int, height: Int, width: Int,
        into output: UnsafeMutablePointer<Float>
    ) {
        let outHeight = height / 2
        let outWidth = width / 2
        for c in 0..<channels {
            for y in 0..<outHeight {
                let top = input + (c * height + 2 * y) * width
                let bottom = top + width
                let target = output + (c * outHeight + y) * outWidth
                for x in 0..<outWidth {
                    target[x] = (top[2 * x] + top[2 * x + 1] + bottom[2 * x] + bottom[2 * x + 1]) * 0.25
                }
            }
        }
    }

    /// Per-channel mean, then per-channel standard deviation, as the heads of both networks
    /// compute them: `var = mean(z * z) - mean(z)^2`, clamped at 1e-6 before the square root.
    static func meanAndDeviation(
        _ input: UnsafePointer<Float>, channels: Int, count: Int, into features: UnsafeMutablePointer<Float>
    ) {
        for c in 0..<channels {
            let plane = input + c * count
            var sum = 0.0
            var squares = 0.0
            for i in 0..<count {
                let v = plane[i]
                sum += Double(v)
                squares += Double(v * v)
            }
            let mean = Float(sum / Double(count))
            let variance = Float(squares / Double(count)) - mean * mean
            features[c] = mean
            features[channels + c] = max(variance, 1e-6).squareRoot()
        }
    }

    /// `weight . features + bias` for one row of a `Linear` layer.
    static func dot(
        _ weight: UnsafePointer<Float>, _ features: UnsafePointer<Float>, count: Int, bias: Float
    ) -> Float {
        var sum = Double(bias)
        for i in 0..<count {
            sum += Double(weight[i]) * Double(features[i])
        }
        return Float(sum)
    }

    /// `round(x * 255) % 2` with round-half-to-even and a remainder that takes the sign of the
    /// divisor, as `torch.round` and the `%` operator on tensors do.
    static func lsbPlane(_ input: UnsafePointer<Float>, count: Int, into output: UnsafeMutablePointer<Float>) {
        for i in 0..<count {
            var r = (input[i] * 255).rounded(.toNearestOrEven).truncatingRemainder(dividingBy: 2)
            if r < 0 { r += 2 }
            output[i] = r
        }
    }

    /// `out = left * right` for square row-major matrices, as sums of scaled rows of `right`.
    static func multiplySquare(
        _ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>, size: Int,
        into output: UnsafeMutablePointer<Float>
    ) {
        for row in 0..<size {
            let target = output + row * size
            let coefficients = left + row * size
            for i in 0..<size {
                target[i] = 0
            }
            var j = 0
            while j + 4 <= size {
                accumulate4(
                    target, size,
                    right + j * size, right + (j + 1) * size, right + (j + 2) * size, right + (j + 3) * size,
                    coefficients[j], coefficients[j + 1], coefficients[j + 2], coefficients[j + 3])
                j += 4
            }
            while j < size {
                accumulate1(target, size, right + j * size, coefficients[j])
                j += 1
            }
        }
    }

    /// `F.avg_pool2d(x, 5, stride=1, padding=2)`: the window sum, taken row by row with zeros
    /// outside the plane, divided by 25. `padded` holds the plane with a zero border of two.
    static func boxMean5(
        padded: UnsafePointer<Float>, height: Int, width: Int, into output: UnsafeMutablePointer<Float>
    ) {
        let rowLength = width + 4
        for y in 0..<height {
            let target = output + y * width
            for x in 0..<width {
                target[x] = 0
            }
            for ky in 0..<5 {
                let row = padded + (y + ky) * rowLength
                for kx in 0..<5 {
                    let run = row + kx
                    for x in 0..<width {
                        target[x] += run[x]
                    }
                }
            }
            for x in 0..<width {
                target[x] /= 25
            }
        }
    }

    /// `F.max_pool2d(x, 3, stride=1, padding=1)` on one plane. `scratch` needs one plane.
    static func maxPool3(
        _ input: UnsafePointer<Float>, height: Int, width: Int, scratch: UnsafeMutablePointer<Float>,
        into output: UnsafeMutablePointer<Float>
    ) {
        for y in 0..<height {
            let row = input + y * width
            let target = scratch + y * width
            for x in 0..<width {
                var m = row[x]
                if x > 0 { m = max(m, row[x - 1]) }
                if x + 1 < width { m = max(m, row[x + 1]) }
                target[x] = m
            }
        }
        for y in 0..<height {
            let middle = UnsafePointer(scratch) + y * width
            let above = y > 0 ? middle - width : middle
            let below = y + 1 < height ? middle + width : middle
            let target = output + y * width
            for x in 0..<width {
                target[x] = max(middle[x], max(above[x], below[x]))
            }
        }
    }

    /// `F.interpolate(x, size=(outHeight, outWidth), mode="bilinear", align_corners=False)` on
    /// one plane: source coordinate `scale * (i + 0.5) - 0.5`, clamped at zero, in Float32.
    static func bilinearResize(
        _ input: [Float], height: Int, width: Int, outHeight: Int, outWidth: Int
    ) -> [Float] {
        func taps(_ size: Int, _ outSize: Int) -> [(low: Int, high: Int, lowWeight: Float, highWeight: Float)] {
            let scale = Float(size) / Float(outSize)
            return (0..<outSize).map { i in
                let source = max(scale * (Float(i) + 0.5) - 0.5, 0)
                let low = min(Int(source), size - 1)
                let high = low < size - 1 ? low + 1 : low
                let highWeight = source - Float(low)
                return (low, high, 1 - highWeight, highWeight)
            }
        }
        let rows = taps(height, outHeight)
        let columns = taps(width, outWidth)
        var output = [Float](repeating: 0, count: outHeight * outWidth)
        for y in 0..<outHeight {
            let r = rows[y]
            for x in 0..<outWidth {
                let c = columns[x]
                let top = c.lowWeight * input[r.low * width + c.low] + c.highWeight * input[r.low * width + c.high]
                let bottom =
                    c.lowWeight * input[r.high * width + c.low] + c.highWeight * input[r.high * width + c.high]
                output[y * outWidth + x] = r.lowWeight * top + r.highWeight * bottom
            }
        }
        return output
    }

    static func sigmoid(_ x: Float) -> Float {
        1 / (1 + exp(-x))
    }
}
