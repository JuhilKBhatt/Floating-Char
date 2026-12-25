import Foundation

/// Deterministic pre-encode sizing plan for storing animated video/GIF frames in GPU-private RAM.
public struct RAMBakePlan: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let frameStride: Int
    public let estimatedFrameCount: Int
    public let effectiveFPS: Double
    public let estimatedBytes: Int
    public let bytesPerFrame: Int

    public init(
        width: Int,
        height: Int,
        frameStride: Int,
        estimatedFrameCount: Int,
        effectiveFPS: Double,
        estimatedBytes: Int,
        bytesPerFrame: Int
    ) {
        self.width = width
        self.height = height
        self.frameStride = frameStride
        self.estimatedFrameCount = estimatedFrameCount
        self.effectiveFPS = effectiveFPS
        self.estimatedBytes = estimatedBytes
        self.bytesPerFrame = bytesPerFrame
    }
}

/// Pure planner selecting the highest-quality RAM frame-bank geometry that fits within a strict
/// memory budget so total process footprint (`phys_footprint`) stays under 200 MB.
public enum RAMFrameBankPlanner {
    public static let defaultBudgetMB: Int = 64
    public static let supportedBudgetsMB: [Int] = [0, 32, 48, 64, 96]
    public static let budgetRangeMB: ClosedRange<Int> = 0...96

    /// Maximum array slices guaranteed by Metal `type2DArray` on macOS GPUs.
    public static let maxArraySlices = 2048

    /// Hardware NV12 (4:2:0 Y + half-res CbCr) = 1.5 bytes/pixel (2.67× smaller than BGRA8).
    public static let nv12BytesPerPixel: Double = 1.5
    public static let rgbaBytesPerPixel: Double = 4.0
    public static let defaultBytesPerPixel: Double = nv12BytesPerPixel

    /// Store full isotropic square pixels so NV12 chroma never collapses vertically.
    public static let verticalCompressionFactor: Double = 1.0

    /// Minimum horizontal quality floor for HD/4K video RAM baking. Videos that cannot fit
    /// at >= 640 px wide (isotropic) fall back to full-resolution zero-copy `VideoFrameProvider`.
    private static let primaryMaxDimensions = [1024, 960, 896, 832, 768, 704, 640]
    private static let fallbackMaxDimensions = [768, 704, 640]
    private static let gifMaxDimensions = [640, 512, 448, 384, 320, 256, 224]
    private static let minimumEdge = 16

    /// Computes a pre-encode plan for a video with known dimensions, duration, and nominal FPS.
    /// Returns `nil` when `budgetMB <= 0`, inputs are invalid, or no candidate fits within budget.
    public static func planVideo(
        naturalWidth: Int,
        naturalHeight: Int,
        durationSeconds: Double,
        nominalFPS: Double,
        maxPlaybackFPS: Double,
        budgetMB: Int,
        bytesPerPixel: Double = nv12BytesPerPixel
    ) -> RAMBakePlan? {
        guard budgetMB > 0,
              naturalWidth > 0, naturalHeight > 0,
              durationSeconds.isFinite, durationSeconds > 0,
              nominalFPS.isFinite, nominalFPS > 0,
              maxPlaybackFPS.isFinite, maxPlaybackFPS > 0,
              bytesPerPixel.isFinite, bytesPerPixel > 0 else {
            return nil
        }

        let effectiveBudgetMB = min(budgetMB, budgetRangeMB.upperBound)
        let budgetBytes = effectiveBudgetMB * 1024 * 1024
        let targetFPS = max(15.0, min(nominalFPS, maxPlaybackFPS))
        let baseStride = max(1, Int(floor(nominalFPS / targetFPS)))

        // Try base stride across descending crisp HD cell-sampling resolutions first.
        if let fit = firstFittingPlan(
            naturalWidth: naturalWidth,
            naturalHeight: naturalHeight,
            durationSeconds: durationSeconds,
            nominalFPS: nominalFPS,
            stride: baseStride,
            maxDimensions: primaryMaxDimensions,
            budgetBytes: budgetBytes,
            bytesPerPixel: bytesPerPixel
        ) {
            return fit
        }

        // If still over budget, step stride higher (e.g. 60fps -> 30fps -> 20fps -> 15fps).
        let higherStrides = [max(2, baseStride + 1), max(3, baseStride + 2), max(4, baseStride * 2)]
        var tried: Set<Int> = [baseStride]
        for stride in higherStrides where tried.insert(stride).inserted {
            if let fit = firstFittingPlan(
                naturalWidth: naturalWidth,
                naturalHeight: naturalHeight,
                durationSeconds: durationSeconds,
                nominalFPS: nominalFPS,
                stride: stride,
                maxDimensions: fallbackMaxDimensions,
                budgetBytes: budgetBytes,
                bytesPerPixel: bytesPerPixel
            ) {
                return fit
            }
        }

        return nil
    }

    /// Computes a pre-encode plan for an animated GIF with known frame count and dimensions.
    /// Returns `nil` when `budgetMB <= 0`, inputs are invalid, or frames exceed budget/slice limits.
    public static func planGIF(
        width: Int,
        height: Int,
        frameCount: Int,
        averageFPS: Double = 15.0,
        budgetMB: Int,
        bytesPerPixel: Double = rgbaBytesPerPixel
    ) -> RAMBakePlan? {
        guard budgetMB > 0,
              width > 0, height > 0,
              frameCount > 0, frameCount <= maxArraySlices,
              bytesPerPixel.isFinite, bytesPerPixel > 0 else {
            return nil
        }

        let effectiveBudgetMB = min(budgetMB, budgetRangeMB.upperBound)
        let budgetBytes = effectiveBudgetMB * 1024 * 1024
        let rawMaxEdge = max(width, height)
        let candidateEdges = gifMaxDimensions.filter { $0 < rawMaxEdge }
        let edgesToTry = [rawMaxEdge] + candidateEdges

        for maxEdge in edgesToTry {
            let scaled = scaledEvenSize(width: width, height: height, maxDimension: maxEdge)
            let bytesPerFrame = max(1, Int(ceil(Double(scaled.width * scaled.height) * bytesPerPixel)))
            let (totalBytes, overflow) = bytesPerFrame.multipliedReportingOverflow(by: frameCount)
            if !overflow && totalBytes <= budgetBytes {
                return RAMBakePlan(
                    width: scaled.width,
                    height: scaled.height,
                    frameStride: 1,
                    estimatedFrameCount: frameCount,
                    effectiveFPS: max(1.0, averageFPS),
                    estimatedBytes: totalBytes,
                    bytesPerFrame: bytesPerFrame
                )
            }
        }

        return nil
    }

    public static func scaledEvenSize(width: Int, height: Int, maxDimension: Int) -> (width: Int, height: Int) {
        let maxEdge = max(width, height)
        let scale = maxEdge > maxDimension ? Double(maxDimension) / Double(maxEdge) : 1.0
        let rawW = max(minimumEdge, Int((Double(width) * scale).rounded()))
        let rawH = max(minimumEdge, Int((Double(height) * scale).rounded()))
        let evenW = max(minimumEdge, rawW & ~1)
        let evenH = max(minimumEdge, rawH & ~1)
        return (evenW, evenH)
    }

    /// Anisotropically scales a source frame for ~2:1 ASCII cells, preserving horizontal detail
    /// while reducing wasted vertical pixels so the frame bank stays compact.
    public static func scaledAnisotropicEvenSize(
        width: Int,
        height: Int,
        maxWidth: Int,
        verticalFactor: Double = verticalCompressionFactor
    ) -> (width: Int, height: Int) {
        let s = min(1.0, Double(maxWidth) / Double(max(1, width)))
        let rawW = max(minimumEdge, Int((Double(width) * s).rounded()))
        let rawH = max(minimumEdge, Int((Double(height) * s * verticalFactor).rounded()))
        let evenW = max(minimumEdge, rawW & ~1)
        let evenH = max(minimumEdge, rawH & ~1)
        return (evenW, evenH)
    }

    private static func firstFittingPlan(
        naturalWidth: Int,
        naturalHeight: Int,
        durationSeconds: Double,
        nominalFPS: Double,
        stride: Int,
        maxDimensions: [Int],
        budgetBytes: Int,
        bytesPerPixel: Double
    ) -> RAMBakePlan? {
        let effectiveFPS = max(1.0, nominalFPS / Double(stride))
        let estimatedFrames = max(1, Int(ceil(durationSeconds * effectiveFPS)))
        guard estimatedFrames <= maxArraySlices else { return nil }

        let minQualityWidth = min(naturalWidth, 640)
        for maxDim in maxDimensions where maxDim >= minQualityWidth {
            let scaled = scaledAnisotropicEvenSize(width: naturalWidth, height: naturalHeight, maxWidth: maxDim)
            let bytesPerFrame = max(1, Int(ceil(Double(scaled.width * scaled.height) * bytesPerPixel)))
            let (totalBytes, overflow) = bytesPerFrame.multipliedReportingOverflow(by: estimatedFrames)
            if !overflow && totalBytes <= budgetBytes {
                return RAMBakePlan(
                    width: scaled.width,
                    height: scaled.height,
                    frameStride: stride,
                    estimatedFrameCount: estimatedFrames,
                    effectiveFPS: effectiveFPS,
                    estimatedBytes: totalBytes,
                    bytesPerFrame: bytesPerFrame
                )
            }
        }
        return nil
    }
}
