import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Foundation

/// Scoped Apple Neural Engine CoreML runner for `U²-Net` (`320×320`, Apache 2.0).
///
/// Designed specifically for **every-frame** video and animated GIF foreground matting:
/// runs at `~35–43 ms/frame` on Apple Silicon ANE (`computeUnits = .all`) so a 22-second
/// 30 FPS clip (662 frames) extracts cleanly in `~25–30s` inside `--matte-worker`.
public final class U2NetMattingEngine {
    public static let inputDimension = 320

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

    public init(compiledModelURL: URL) throws {
        self.compiledModelURL = compiledModelURL

        let candidateUnits: [MLComputeUnits] = [.all, .cpuAndGPU, .cpuOnly]
        var loaded: MLModel?
        var chosen: MLComputeUnits = .cpuOnly
        var lastError: Error?
        for units in candidateUnits {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = units
            do {
                loaded = try MLModel(contentsOf: compiledModelURL, configuration: cfg)
                chosen = units
                break
            } catch {
                lastError = error
            }
        }
        guard let initialModel = loaded else {
            throw lastError ?? MediaError.corruptMedia("Failed to load U2Net CoreML model.")
        }

        self.model = initialModel
        self.activeComputeUnits = chosen

        let inputNames = initialModel.modelDescription.inputDescriptionsByName
        self.inputFeatureName = inputNames["image"] != nil ? "image" : (inputNames.keys.sorted().first ?? "image")
        let outputNames = initialModel.modelDescription.outputDescriptionsByName
        self.outputFeatureName = outputNames["saliency"] != nil ? "saliency" : (outputNames.keys.sorted().first ?? "saliency")

        let dim = Self.inputDimension
        let array = try MLMultiArray(shape: [1, 3, NSNumber(value: dim), NSNumber(value: dim)], dataType: .float32)
        guard array.strides.count == 4 else {
            throw MediaError.corruptMedia("Unexpected U2Net input tensor rank: \(array.strides.count)")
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
        let preparedImage = Self.enhanceIfLowRes(cgImage, ciContext: ciContext)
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
            ctx.interpolationQuality = .medium
            ctx.draw(preparedImage, in: CGRect(x: 0, y: 0, width: dim, height: dim))
            return true
        }
        guard drew else {
            throw MediaError.corruptMedia("Failed to rasterize frame for U2Net.")
        }

        fillInputTensor()
        return try runPrediction(targetWidth: max(1, targetWidth), targetHeight: max(1, targetHeight))
    }

    public func predictMaskBytes(
        pixelBuffer: CVPixelBuffer,
        targetWidth: Int,
        targetHeight: Int
    ) throws -> [UInt8] {
        // Route through CGImage + CGContext so video frames share exact top-left orientation
        // with photos, GIFs, and Metal textures.
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0,
              let cgImage = ciContext.createCGImage(ciImage, from: extent) else {
            throw MediaError.zeroDimensions
        }
        return try predictMaskBytes(cgImage: cgImage, targetWidth: targetWidth, targetHeight: targetHeight)
    }

    static func enhanceIfLowRes(_ image: CGImage, ciContext: CIContext) -> CGImage {
        guard max(image.width, image.height) < 720 else { return image }
        let ci = CIImage(cgImage: image)
        guard let filter = CIFilter(name: "CIUnsharpMask") else { return image }
        filter.setValue(ci, forKey: kCIInputImageKey)
        filter.setValue(1.4, forKey: kCIInputRadiusKey)
        filter.setValue(0.45, forKey: kCIInputIntensityKey)
        guard let output = filter.outputImage,
              let sharpened = ciContext.createCGImage(output, from: ci.extent) else {
            return image
        }
        return sharpened
    }

    private func fillInputTensor() {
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
                        if strideX == 1 {
                            for y in 0..<dim {
                                let srcRow = y * dim * 4
                                let dstRow = y * strideY
                                for x in 0..<dim {
                                    let si = srcRow + x * 4
                                    let di = dstRow + x
                                    rBase[di] = rp[Int(srcPtr[si])]
                                    gBase[di] = gp[Int(srcPtr[si + 1])]
                                    bBase[di] = bp[Int(srcPtr[si + 2])]
                                }
                            }
                        } else {
                            for y in 0..<dim {
                                let srcRow = y * dim * 4
                                let dstRow = y * strideY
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
            if fallbackOrder.isEmpty { throw error }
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
        throw MediaError.corruptMedia("U2Net produced invalid non-finite saliency output.")
    }

    private func executeSinglePass(targetWidth: Int, targetHeight: Int) throws -> [UInt8]? {
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            inputFeatureName: MLFeatureValue(multiArray: inputArray)
        ])
        let output = try model.prediction(from: provider)
        guard let outArray = output.featureValue(for: outputFeatureName)?.multiArrayValue else {
            throw MediaError.corruptMedia("U2Net output '\(outputFeatureName)' is missing.")
        }
        return Self.decodeSaliencyToMaskBytes(outArray, targetWidth: targetWidth, targetHeight: targetHeight)
    }

    private static func decodeSaliencyToMaskBytes(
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

        let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
        var minProbe: Float = .greatestFiniteMagnitude
        var maxProbe: Float = -.greatestFiniteMagnitude
        for sy in [0, srcH / 4, srcH / 2, (srcH * 3) / 4, srcH - 1] {
            for sx in [0, srcW / 4, srcW / 2, (srcW * 3) / 4, srcW - 1] {
                let v = ptr[sy * strideY + sx * strideX]
                if !v.isFinite { return nil }
                if v < minProbe { minProbe = v }
                if v > maxProbe { maxProbe = v }
            }
        }
        let applySigmoid = minProbe < -0.1 || maxProbe > 1.1

        var out = [UInt8](repeating: 0, count: targetWidth * targetHeight)
        for ty in 0..<targetHeight {
            let y0 = (ty * srcH) / targetHeight
            let y1 = min(srcH, max(y0 + 1, ((ty + 1) * srcH) / targetHeight))
            for tx in 0..<targetWidth {
                let x0 = (tx * srcW) / targetWidth
                let x1 = min(srcW, max(x0 + 1, ((tx + 1) * srcW) / targetWidth))

                var sum: Float = 0
                var count = 0
                for sy in y0..<y1 {
                    let row = sy * strideY
                    for sx in x0..<x1 {
                        let v = ptr[row + sx * strideX]
                        let prob: Float = applySigmoid
                            ? (1.0 / (1.0 + exp(-min(20.0, max(-20.0, v)))))
                            : min(1.0, max(0.0, v))
                        sum += prob
                        count += 1
                    }
                }
                let avg = count > 0 ? (sum / Float(count)) : 0
                out[ty * targetWidth + tx] = UInt8((min(1.0, max(0.0, avg)) * 255.0).rounded())
            }
        }
        return out
    }
}
