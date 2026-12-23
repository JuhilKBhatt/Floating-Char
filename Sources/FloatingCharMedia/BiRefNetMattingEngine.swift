import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Foundation

/// Scoped CoreML runner for `BiRefNet-Lite` (MIT).
///
/// Always instantiate locally inside an extraction job and let it deallocate immediately
/// when finished so `MLModel` weights and GPU/ANE buffers are freed completely (`0 MB` steady-state).
public final class BiRefNetMattingEngine {
    public static let inputDimension = 1024

    private let compiledModelURL: URL
    private var model: MLModel
    private var activeComputeUnits: MLComputeUnits
    private let inputFeatureName: String
    private let outputFeatureName: String
    private let inputArray: MLMultiArray
    private let inputStrideC: Int
    private let inputStrideY: Int
    private let inputStrideX: Int

    private var rgbaBytes: [UInt8]
    private let srgbColorSpace: CGColorSpace
    private let ciContext: CIContext

    private let lutR: [Float]
    private let lutG: [Float]
    private let lutB: [Float]

    public init(compiledModelURL: URL, preferGPU: Bool = true) throws {
        self.compiledModelURL = compiledModelURL

        // Skip .all (ANE): BiRefNet-Lite's grid_sample/Swin ops stall CoreML's ANE compiler.
        // .cpuAndGPU compiles quickly (~17s first run) and executes in ~1.9s/frame on Apple Silicon.
        let candidateUnits: [MLComputeUnits] = preferGPU ? [.cpuAndGPU, .cpuOnly] : [.cpuOnly]
        var loadedModel: MLModel?
        var loadedUnits: MLComputeUnits = .cpuOnly
        var lastError: Error?
        for units in candidateUnits {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = units
            do {
                loadedModel = try MLModel(contentsOf: compiledModelURL, configuration: cfg)
                loadedUnits = units
                break
            } catch {
                lastError = error
            }
        }
        guard let initialModel = loadedModel else {
            throw lastError ?? MediaError.corruptMedia("Failed to load BiRefNet-Lite CoreML model.")
        }

        self.model = initialModel
        self.activeComputeUnits = loadedUnits

        let inputNames = initialModel.modelDescription.inputDescriptionsByName
        if inputNames["image"] != nil {
            self.inputFeatureName = "image"
        } else if let first = inputNames.keys.sorted().first {
            self.inputFeatureName = first
        } else {
            throw MediaError.corruptMedia("BiRefNet model exposes no input features.")
        }

        let outputNames = initialModel.modelDescription.outputDescriptionsByName
        if outputNames["mask_logits"] != nil {
            self.outputFeatureName = "mask_logits"
        } else if outputNames["logits"] != nil {
            self.outputFeatureName = "logits"
        } else if let first = outputNames.keys.sorted().first {
            self.outputFeatureName = first
        } else {
            throw MediaError.corruptMedia("BiRefNet model exposes no output features.")
        }

        let dim = Self.inputDimension
        let array = try MLMultiArray(shape: [1, 3, NSNumber(value: dim), NSNumber(value: dim)], dataType: .float32)
        guard array.strides.count == 4 else {
            throw MediaError.corruptMedia("Unexpected BiRefNet input tensor rank: \(array.strides.count)")
        }
        self.inputArray = array
        self.inputStrideC = array.strides[1].intValue
        self.inputStrideY = array.strides[2].intValue
        self.inputStrideX = array.strides[3].intValue

        self.rgbaBytes = [UInt8](repeating: 0, count: dim * dim * 4)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        self.srgbColorSpace = srgb
        self.ciContext = CIContext(options: [
            .workingColorSpace: srgb,
            .outputColorSpace: srgb,
            .useSoftwareRenderer: false
        ])

        self.lutR = (0..<256).map { (Float($0) / 255.0 - 0.485) / 0.229 }
        self.lutG = (0..<256).map { (Float($0) / 255.0 - 0.456) / 0.224 }
        self.lutB = (0..<256).map { (Float($0) / 255.0 - 0.406) / 0.225 }
    }

    public func predictMaskBytes(
        cgImage: CGImage,
        targetWidth: Int,
        targetHeight: Int
    ) throws -> [UInt8] {
        let dim = Self.inputDimension
        let bytesPerRow = dim * 4
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let drew = rgbaBytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: dim,
                    height: dim,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: srgbColorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dim, height: dim))
            return true
        }
        guard drew else {
            throw MediaError.corruptMedia("Failed to rasterize frame for BiRefNet-Lite.")
        }

        fillInputTensorFromRGBABuffer()
        return try runPrediction(targetWidth: max(1, targetWidth), targetHeight: max(1, targetHeight))
    }

    public func predictMaskBytes(
        pixelBuffer: CVPixelBuffer,
        targetWidth: Int,
        targetHeight: Int
    ) throws -> [UInt8] {
        let dim = Self.inputDimension
        let bytesPerRow = dim * 4
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let srcExtent = ciImage.extent
        guard srcExtent.width > 0, srcExtent.height > 0 else {
            throw MediaError.zeroDimensions
        }

        let sx = CGFloat(dim) / srcExtent.width
        let sy = CGFloat(dim) / srcExtent.height
        let scaled = ciImage
            .transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))

        rgbaBytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            ciContext.render(
                scaled,
                toBitmap: base,
                rowBytes: bytesPerRow,
                bounds: CGRect(x: 0, y: 0, width: dim, height: dim),
                format: .RGBA8,
                colorSpace: srgbColorSpace
            )
        }

        fillInputTensorFromRGBABuffer()
        return try runPrediction(targetWidth: max(1, targetWidth), targetHeight: max(1, targetHeight))
    }

    private func fillInputTensorFromRGBABuffer() {
        let dim = Self.inputDimension
        let dstBase = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
        let strideC = inputStrideC
        let strideY = inputStrideY
        let strideX = inputStrideX

        let rBase = dstBase
        let gBase = dstBase.advanced(by: strideC)
        let bBase = dstBase.advanced(by: strideC * 2)

        rgbaBytes.withUnsafeBufferPointer { src in
            guard let srcPtr = src.baseAddress else { return }
            lutR.withUnsafeBufferPointer { lR in
                lutG.withUnsafeBufferPointer { lG in
                    lutB.withUnsafeBufferPointer { lB in
                        let rp = lR.baseAddress!
                        let gp = lG.baseAddress!
                        let bp = lB.baseAddress!
                        for y in 0..<dim {
                            let srcRow = y * dim * 4
                            let dstRow = y * strideY
                            if strideX == 1 {
                                for x in 0..<dim {
                                    let si = srcRow + x * 4
                                    let di = dstRow + x
                                    rBase[di] = rp[Int(srcPtr[si])]
                                    gBase[di] = gp[Int(srcPtr[si + 1])]
                                    bBase[di] = bp[Int(srcPtr[si + 2])]
                                }
                            } else {
                                for x in 0..<dim {
                                    let si = srcRow + x * 4
                                    let di = dstRow + x * strideX
                                    rBase[di] = rp[Int(srcPtr[si])]
                                    gBase[di] = gp[Int(srcPtr[si + 1])]
                                    bBase[di] = bp[Int(srcPtr[si + 2])]
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func runPrediction(targetWidth: Int, targetHeight: Int) throws -> [UInt8] {
        let fallbackOrder: [MLComputeUnits] = switch activeComputeUnits {
        case .all: [.cpuAndGPU, .cpuOnly]
        case .cpuAndGPU: [.cpuOnly]
        default: []
        }

        do {
            if let result = try executeSinglePass(targetWidth: targetWidth, targetHeight: targetHeight) {
                return result
            }
        } catch {
            if fallbackOrder.isEmpty {
                throw error
            }
        }

        for units in fallbackOrder {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = units
            if let reloaded = try? MLModel(contentsOf: compiledModelURL, configuration: cfg) {
                model = reloaded
                activeComputeUnits = units
                if let result = try? executeSinglePass(targetWidth: targetWidth, targetHeight: targetHeight) {
                    return result
                }
            }
        }

        throw MediaError.corruptMedia("BiRefNet-Lite produced invalid non-finite logits.")
    }

    private func executeSinglePass(targetWidth: Int, targetHeight: Int) throws -> [UInt8]? {
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            inputFeatureName: MLFeatureValue(multiArray: inputArray)
        ])
        let output = try model.prediction(from: provider)
        guard let outArray = output.featureValue(for: outputFeatureName)?.multiArrayValue else {
            throw MediaError.corruptMedia("BiRefNet-Lite output '\(outputFeatureName)' is missing.")
        }

        return Self.decodeLogitsToMaskBytes(
            outArray,
            targetWidth: targetWidth,
            targetHeight: targetHeight
        )
    }

    private static func decodeLogitsToMaskBytes(
        _ array: MLMultiArray,
        targetWidth: Int,
        targetHeight: Int
    ) -> [UInt8]? {
        let rank = array.shape.count
        guard rank >= 2, array.strides.count == rank else { return nil }

        let srcH = array.shape[rank - 2].intValue
        let srcW = array.shape[rank - 1].intValue
        let strideY = array.strides[rank - 2].intValue
        let strideX = array.strides[rank - 1].intValue
        guard srcW > 0, srcH > 0 else { return nil }

        let dataType = array.dataType
        let ptr = array.dataPointer

        @inline(__always)
        func readLogit(y: Int, x: Int) -> Float {
            let idx = y * strideY + x * strideX
            switch dataType {
            case .float32:
                return ptr.assumingMemoryBound(to: Float.self)[idx]
            case .float16:
                return Float(ptr.assumingMemoryBound(to: Float16.self)[idx])
            case .double:
                return Float(ptr.assumingMemoryBound(to: Double.self)[idx])
            default:
                return array[[0, 0, y, x] as [NSNumber]].floatValue
            }
        }

        // Quick non-finite sanity probe before full area-average.
        for sy in [0, srcH / 4, srcH / 2, (srcH * 3) / 4, srcH - 1] {
            for sx in [0, srcW / 4, srcW / 2, (srcW * 3) / 4, srcW - 1] {
                if !readLogit(y: sy, x: sx).isFinite {
                    return nil
                }
            }
        }

        var out = [UInt8](repeating: 0, count: targetWidth * targetHeight)
        for ty in 0..<targetHeight {
            let y0 = (ty * srcH) / targetHeight
            let y1 = max(y0 + 1, ((ty + 1) * srcH) / targetHeight)
            let yEnd = min(srcH, y1)
            for tx in 0..<targetWidth {
                let x0 = (tx * srcW) / targetWidth
                let x1 = max(x0 + 1, ((tx + 1) * srcW) / targetWidth)
                let xEnd = min(srcW, x1)

                var sum: Float = 0
                var count = 0
                for sy in y0..<yEnd {
                    for sx in x0..<xEnd {
                        let logit = readLogit(y: sy, x: sx)
                        if !logit.isFinite {
                            return nil
                        }
                        let clamped = min(20.0, max(-20.0, logit))
                        sum += 1.0 / (1.0 + exp(-clamped))
                        count += 1
                    }
                }
                let prob = count > 0 ? (sum / Float(count)) : 0
                out[ty * targetWidth + tx] = UInt8((min(1.0, max(0.0, prob)) * 255.0).rounded())
            }
        }
        return out
    }

    /// Lightweight temporal EMA smoothing across sequential video/GIF frames.
    /// Automatically resets on hard scene cuts when average normalized delta exceeds `sceneCutThreshold`.
    public static func applyTemporalEMA(
        current: [UInt8],
        previous: [UInt8]?,
        currentWeight: Float = 0.72,
        sceneCutThreshold: Float = 0.22
    ) -> [UInt8] {
        guard let previous, previous.count == current.count, !current.isEmpty else {
            return current
        }

        let w = min(1.0, max(0.0, currentWeight))
        let invW = 1.0 - w
        var deltaSum: Int = 0
        for i in 0..<current.count {
            deltaSum += abs(Int(current[i]) - Int(previous[i]))
        }
        let meanDelta = Float(deltaSum) / (Float(current.count) * 255.0)
        if meanDelta > sceneCutThreshold {
            return current
        }

        var blended = [UInt8](repeating: 0, count: current.count)
        for i in 0..<current.count {
            let v = w * Float(current[i]) + invW * Float(previous[i])
            blended[i] = UInt8(min(255, max(0, Int(v.rounded()))))
        }
        return blended
    }
}
