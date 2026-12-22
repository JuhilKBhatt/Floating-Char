import AVFoundation
import CoreGraphics
import CoreVideo
import FloatingCharCore
import Foundation
import ImageIO
import Metal
import Vision

/// GPU-private `type2DArray` sequence of `.r8Unorm` subject masks sampled at `sampleFPS`.
/// For a 25s video at 10 Hz and `160×160`, the entire mask bank uses only ~6.1 MB of GPU RAM.
public final class SubjectMaskBank: @unchecked Sendable {
    public let textureArray: MTLTexture
    public let frameCount: Int
    public let sampleFPS: Double
    public let memoryBytes: Int

    public var memoryMB: Double { Double(memoryBytes) / (1024.0 * 1024.0) }

    public init(
        textureArray: MTLTexture,
        frameCount: Int,
        sampleFPS: Double,
        memoryBytes: Int
    ) {
        precondition(textureArray.textureType == .type2DArray, "SubjectMaskBank requires a type2DArray texture.")
        precondition(frameCount > 0 && frameCount <= textureArray.arrayLength, "Invalid frame count for mask bank.")
        self.textureArray = textureArray
        self.frameCount = frameCount
        self.sampleFPS = max(0.5, sampleFPS)
        self.memoryBytes = max(0, memoryBytes)
    }

    @inline(__always)
    public func sliceIndex(forTime seconds: Double) -> Int {
        guard frameCount > 0, seconds.isFinite, seconds >= 0 else { return 0 }
        let raw = Int((seconds * sampleFPS).rounded(.down))
        return max(0, raw) % frameCount
    }

    @inline(__always)
    public func sliceIndex(forFrame index: Int) -> Int {
        guard frameCount > 0 else { return 0 }
        return ((index % frameCount) + frameCount) % frameCount
    }
}

/// Generates soft foreground subject masks for photos, GIFs, and videos using Apple's native
/// Neural Engine `Vision` framework (`VNGenerateForegroundInstanceMaskRequest` with automatic
/// attention-based saliency fallback for wide scenes without isolated cutouts).
public enum SubjectMaskGenerator {
    private static let blitBatchSize = 4

    /// Computes a `targetWidth × targetHeight` grayscale (`0...255`) subject mask.
    public static func computeMaskBytes(
        from handler: VNImageRequestHandler,
        targetWidth: Int,
        targetHeight: Int
    ) -> [UInt8] {
        let w = max(1, targetWidth)
        let h = max(1, targetHeight)

        // 1. Primary: Neural Engine foreground instance cutout (best for characters, objects, vehicles).
        let fgReq = VNGenerateForegroundInstanceMaskRequest()
        if (try? handler.perform([fgReq])) != nil,
           let obs = fgReq.results?.first,
           !obs.allInstances.isEmpty,
           let maskPB = try? obs.generateMask(forInstances: obs.allInstances) {
            return resampleFloatPixelBuffer(maskPB, targetWidth: w, targetHeight: h, normalizeSaliency: false)
        }

        // 2. Fallback: Attention-based saliency (works on wide scenes, landscapes, and stylized art).
        let attReq = VNGenerateAttentionBasedSaliencyImageRequest()
        if (try? handler.perform([attReq])) != nil,
           let obs = attReq.results?.first {
            let pb = obs.pixelBuffer
            if let bytes = resampleSaliencyBufferIfNonFlat(pb, targetWidth: w, targetHeight: h) {
                return bytes
            }
        }

        // 3. Flat synthetic image fallback (e.g. solid-color unit-test fixtures).
        return makeCenteredRadialMask(width: w, height: h)
    }

    public static func makeSingleSliceMaskTexture(
        bytes: [UInt8],
        width: Int,
        height: Int,
        device: MTLDevice
    ) throws -> MTLTexture {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2DArray
        desc.pixelFormat = .r8Unorm
        desc.width = max(1, width)
        desc.height = max(1, height)
        desc.arrayLength = 1
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        guard let tex = device.makeTexture(descriptor: desc) else {
            throw MediaError.metalAllocationFailed
        }
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, desc.width, desc.height),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: desc.width,
                bytesPerImage: desc.width * desc.height
            )
        }
        return tex
    }

    public static func generatePhotoMaskTexture(
        from url: URL,
        device: MTLDevice,
        dimension: Int = 512
    ) throws -> MTLTexture {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaError.fileNotFound(url.lastPathComponent)
        }

        let cgImage: CGImage = try autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
                  CGImageSourceGetCount(source) > 0 else {
                throw MediaError.corruptMedia(url.lastPathComponent)
            }
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
                kCGImageSourceShouldCacheImmediately: false
            ]
            guard let img = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
                    ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw MediaError.corruptMedia(url.lastPathComponent)
            }
            return img
        }

        let dim = max(16, dimension)
        let bytes: [UInt8] = autoreleasepool {
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            return computeMaskBytes(from: handler, targetWidth: dim, targetHeight: dim)
        }
        return try makeSingleSliceMaskTexture(bytes: bytes, width: dim, height: dim, device: device)
    }

    public static func generateInitialVideoMaskTexture(
        from url: URL,
        device: MTLDevice,
        dimension: Int = 256
    ) async throws -> MTLTexture {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaError.fileNotFound(url.lastPathComponent)
        }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        let cgImage = try await generator.image(at: .zero).image
        let dim = max(16, dimension)
        let bytes: [UInt8] = autoreleasepool {
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            return computeMaskBytes(from: handler, targetWidth: dim, targetHeight: dim)
        }
        return try makeSingleSliceMaskTexture(bytes: bytes, width: dim, height: dim, device: device)
    }

    public static func encodeGIFMaskBank(
        url: URL,
        device: MTLDevice,
        dimension: Int = 160,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) async throws -> SubjectMaskBank? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaError.fileNotFound(url.lastPathComponent)
        }
        guard let queue = device.makeCommandQueue() else {
            throw MediaError.metalAllocationFailed
        }

        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            throw MediaError.corruptMedia(url.lastPathComponent)
        }
        let totalFrames = CGImageSourceGetCount(imageSource)
        guard totalFrames > 0 else {
            throw MediaError.corruptMedia("GIF contains no frames.")
        }

        let sliceCount = min(RAMFrameBankPlanner.maxArraySlices, totalFrames)
        let dim = max(16, dimension)
        let bytesPerImage = dim * dim

        let stagingDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: dim,
            height: dim,
            mipmapped: false
        )
        stagingDesc.usage = [.shaderRead]
        stagingDesc.storageMode = .shared

        let poolCount = min(blitBatchSize, sliceCount)
        var stagingPool: [MTLTexture] = []
        stagingPool.reserveCapacity(poolCount)
        for _ in 0..<poolCount {
            guard let tex = device.makeTexture(descriptor: stagingDesc) else {
                throw MediaError.metalAllocationFailed
            }
            stagingPool.append(tex)
        }

        let arrayDesc = MTLTextureDescriptor()
        arrayDesc.textureType = .type2DArray
        arrayDesc.pixelFormat = .r8Unorm
        arrayDesc.width = dim
        arrayDesc.height = dim
        arrayDesc.arrayLength = sliceCount
        arrayDesc.usage = [.shaderRead]
        arrayDesc.storageMode = .private

        guard let maskArray = device.makeTexture(descriptor: arrayDesc) else {
            throw MediaError.metalAllocationFailed
        }

        var pending: [(source: MTLTexture, slice: Int)] = []
        pending.reserveCapacity(poolCount)
        let origin = MTLOrigin(x: 0, y: 0, z: 0)
        let copySize = MTLSize(width: dim, height: dim, depth: 1)

        func flushBatch() throws {
            guard !pending.isEmpty else { return }
            guard let cb = queue.makeCommandBuffer(),
                  let blit = cb.makeBlitCommandEncoder() else {
                pending.removeAll(keepingCapacity: true)
                throw MediaError.metalAllocationFailed
            }
            for item in pending {
                blit.copy(from: item.source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: copySize, to: maskArray, destinationSlice: item.slice, destinationLevel: 0, destinationOrigin: origin)
            }
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            pending.removeAll(keepingCapacity: true)
        }

        let frameOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        for index in 0..<sliceCount {
            if isCancelled?() == true {
                pending.removeAll()
                return nil
            }
            var flushed = false
            var batchError: Error?
            autoreleasepool {
                guard let image = CGImageSourceCreateImageAtIndex(imageSource, index, frameOptions as CFDictionary) else {
                    return
                }
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                let bytes = computeMaskBytes(from: handler, targetWidth: dim, targetHeight: dim)
                let stagingTex = stagingPool[pending.count]
                bytes.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    stagingTex.replace(
                        region: MTLRegionMake2D(0, 0, dim, dim),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: dim
                    )
                }
                pending.append((stagingTex, index))
                if pending.count >= poolCount {
                    do {
                        try flushBatch()
                        flushed = true
                    } catch {
                        batchError = error
                    }
                }
            }
            if let batchError { throw batchError }
            if flushed {
                onProgress?(min(0.99, Double(index + 1) / Double(sliceCount)))
                await Task.yield()
            }
        }

        try flushBatch()
        guard isCancelled?() != true else { return nil }
        onProgress?(1.0)
        return SubjectMaskBank(
            textureArray: maskArray,
            frameCount: sliceCount,
            sampleFPS: 15.0,
            memoryBytes: sliceCount * bytesPerImage
        )
    }

    public static func encodeVideoMaskBank(
        url: URL,
        device: MTLDevice,
        sampleFPS: Double = 10.0,
        dimension: Int = 160,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) async throws -> SubjectMaskBank? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaError.fileNotFound(url.lastPathComponent)
        }
        guard let queue = device.makeCommandQueue() else {
            throw MediaError.metalAllocationFailed
        }

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = tracks.first else {
            throw MediaError.noVideoTrack
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let nominalFPSRaw = (try? await videoTrack.load(.nominalFrameRate)) ?? 30
        let nominalFPS = Double(nominalFPSRaw > 0 ? nominalFPSRaw : 30)
        let trackRange = try? await videoTrack.load(.timeRange)
        let assetDuration = (try? await asset.load(.duration)) ?? .invalid
        let rawDuration = (trackRange?.duration.isNumeric == true && (trackRange?.duration.seconds ?? 0) > 0)
            ? trackRange!.duration.seconds
            : (assetDuration.isNumeric ? assetDuration.seconds : 0)
        guard rawDuration > 0 else { return nil }

        let isRotated = abs(preferredTransform.b) > 0.5 || abs(preferredTransform.c) > 0.5
        let displaySize = naturalSize.applying(preferredTransform)
        let uprightWidth = max(16, Int(abs(displaySize.width).rounded()))
        let uprightHeight = max(16, Int(abs(displaySize.height).rounded()))

        // Empirical minimum for reliable Vision foreground instance cutouts is ~640 px max edge in 420v.
        let decodeSize = RAMFrameBankPlanner.scaledEvenSize(width: uprightWidth, height: uprightHeight, maxDimension: 640)
        let clampedSampleFPS = max(1.0, min(sampleFPS, nominalFPS))
        let stride = max(1, Int(floor(nominalFPS / clampedSampleFPS)))
        let effectiveSampleFPS = nominalFPS / Double(stride)
        let estimatedSlices = min(RAMFrameBankPlanner.maxArraySlices, max(1, Int(ceil(rawDuration * effectiveSampleFPS))))

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw MediaError.corruptMedia(error.localizedDescription)
        }

        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: decodeSize.width,
            kCVPixelBufferHeightKey as String: decodeSize.height
        ]

        let output: AVAssetReaderOutput
        if isRotated {
            let comp = AVMutableVideoComposition()
            comp.renderSize = CGSize(width: decodeSize.width, height: decodeSize.height)
            comp.frameDuration = CMTime(value: 1, timescale: max(1, Int32(nominalFPS.rounded())))
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: max(rawDuration, 0.1), preferredTimescale: 600))
            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
            let scaleX = CGFloat(decodeSize.width) / max(1, abs(displaySize.width))
            let scaleY = CGFloat(decodeSize.height) / max(1, abs(displaySize.height))
            let transformedBounds = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
            var t = preferredTransform
            t.tx -= transformedBounds.minX
            t.ty -= transformedBounds.minY
            t = t.concatenating(CGAffineTransform(scaleX: scaleX, y: scaleY))
            layerInstruction.setTransform(t, at: .zero)
            instruction.layerInstructions = [layerInstruction]
            comp.instructions = [instruction]

            let compOutput = AVAssetReaderVideoCompositionOutput(videoTracks: [videoTrack], videoSettings: outputSettings)
            compOutput.videoComposition = comp
            compOutput.alwaysCopiesSampleData = false
            output = compOutput
        } else {
            let trackOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: outputSettings)
            trackOutput.alwaysCopiesSampleData = false
            output = trackOutput
        }

        guard reader.canAdd(output) else {
            throw MediaError.corruptMedia("Unable to attach video mask reader output.")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw MediaError.corruptMedia(reader.error?.localizedDescription ?? "Failed to start mask AVAssetReader.")
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        let dim = max(16, dimension)
        let stagingDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: dim,
            height: dim,
            mipmapped: false
        )
        stagingDesc.usage = [.shaderRead]
        stagingDesc.storageMode = .shared

        let poolCount = min(blitBatchSize, estimatedSlices)
        var stagingPool: [MTLTexture] = []
        stagingPool.reserveCapacity(poolCount)
        for _ in 0..<poolCount {
            guard let tex = device.makeTexture(descriptor: stagingDesc) else {
                throw MediaError.metalAllocationFailed
            }
            stagingPool.append(tex)
        }

        let arrayDesc = MTLTextureDescriptor()
        arrayDesc.textureType = .type2DArray
        arrayDesc.pixelFormat = .r8Unorm
        arrayDesc.width = dim
        arrayDesc.height = dim
        arrayDesc.arrayLength = estimatedSlices
        arrayDesc.usage = [.shaderRead]
        arrayDesc.storageMode = .private

        guard let maskArray = device.makeTexture(descriptor: arrayDesc) else {
            throw MediaError.metalAllocationFailed
        }

        var pending: [(source: MTLTexture, slice: Int)] = []
        pending.reserveCapacity(poolCount)
        let origin = MTLOrigin(x: 0, y: 0, z: 0)
        let copySize = MTLSize(width: dim, height: dim, depth: 1)

        func flushBatch() throws {
            guard !pending.isEmpty else { return }
            guard let cb = queue.makeCommandBuffer(),
                  let blit = cb.makeBlitCommandEncoder() else {
                pending.removeAll(keepingCapacity: true)
                throw MediaError.metalAllocationFailed
            }
            for item in pending {
                blit.copy(from: item.source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: copySize, to: maskArray, destinationSlice: item.slice, destinationLevel: 0, destinationOrigin: origin)
            }
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            pending.removeAll(keepingCapacity: true)
        }

        var decodedIndex = 0
        var writtenCount = 0
        var reachedEOF = false
        var lastReport = CFAbsoluteTimeGetCurrent()

        while !reachedEOF && writtenCount < estimatedSlices {
            if isCancelled?() == true {
                pending.removeAll()
                return nil
            }
            var flushed = false
            var batchError: Error?
            autoreleasepool {
                guard let sb = output.copyNextSampleBuffer() else {
                    reachedEOF = true
                    return
                }
                let keep = (decodedIndex % stride == 0)
                decodedIndex += 1
                guard keep, let pb = CMSampleBufferGetImageBuffer(sb) else { return }

                let handler = VNImageRequestHandler(cvPixelBuffer: pb, options: [:])
                let bytes = computeMaskBytes(from: handler, targetWidth: dim, targetHeight: dim)
                let slice = writtenCount
                writtenCount += 1

                let stagingTex = stagingPool[pending.count]
                bytes.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    stagingTex.replace(
                        region: MTLRegionMake2D(0, 0, dim, dim),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: dim
                    )
                }
                pending.append((stagingTex, slice))
                if pending.count >= poolCount {
                    do {
                        try flushBatch()
                        flushed = true
                    } catch {
                        batchError = error
                    }
                }
            }
            if let batchError { throw batchError }
            if flushed {
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastReport >= 0.08 {
                    lastReport = now
                    onProgress?(min(0.99, Double(writtenCount) / Double(max(1, estimatedSlices))))
                }
                await Task.yield()
            }
        }

        try flushBatch()
        guard isCancelled?() != true, writtenCount > 0 else { return nil }
        onProgress?(1.0)
        return SubjectMaskBank(
            textureArray: maskArray,
            frameCount: writtenCount,
            sampleFPS: effectiveSampleFPS,
            memoryBytes: estimatedSlices * dim * dim
        )
    }

    // MARK: - Resampling Helpers

    private static func resampleFloatPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        targetWidth: Int,
        targetHeight: Int,
        normalizeSaliency: Bool
    ) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard srcW > 0, srcH > 0, let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return makeCenteredRadialMask(width: targetWidth, height: targetHeight)
        }

        let ptr = base.assumingMemoryBound(to: Float.self)
        let strideF = bytesPerRow / MemoryLayout<Float>.stride
        var out = [UInt8](repeating: 0, count: targetWidth * targetHeight)

        let scaleX = srcW > 1 ? Float(srcW - 1) / Float(max(1, targetWidth - 1)) : 0
        let scaleY = srcH > 1 ? Float(srcH - 1) / Float(max(1, targetHeight - 1)) : 0

        for y in 0..<targetHeight {
            let fy = Float(y) * scaleY
            let y0 = min(srcH - 1, max(0, Int(fy)))
            let y1 = min(srcH - 1, y0 + 1)
            let ty = fy - Float(y0)
            let row0 = y0 * strideF
            let row1 = y1 * strideF

            for x in 0..<targetWidth {
                let fx = Float(x) * scaleX
                let x0 = min(srcW - 1, max(0, Int(fx)))
                let x1 = min(srcW - 1, x0 + 1)
                let tx = fx - Float(x0)

                let v00 = ptr[row0 + x0]
                let v10 = ptr[row0 + x1]
                let v01 = ptr[row1 + x0]
                let v11 = ptr[row1 + x1]
                let top = v00 + (v10 - v00) * tx
                let bot = v01 + (v11 - v01) * tx
                let val = min(1.0, max(0.0, top + (bot - top) * ty))
                out[y * targetWidth + x] = UInt8((val * 255.0).rounded())
            }
        }
        return out
    }

    private static func resampleSaliencyBufferIfNonFlat(
        _ pixelBuffer: CVPixelBuffer,
        targetWidth: Int,
        targetHeight: Int
    ) -> [UInt8]? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        let strideF = CVPixelBufferGetBytesPerRow(pixelBuffer) / MemoryLayout<Float>.stride
        guard srcW > 0, srcH > 0, let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }

        let ptr = base.assumingMemoryBound(to: Float.self)
        var minV: Float = .greatestFiniteMagnitude
        var maxV: Float = -.greatestFiniteMagnitude
        for y in 0..<srcH {
            let row = y * strideF
            for x in 0..<srcW {
                let v = ptr[row + x]
                if v < minV { minV = v }
                if v > maxV { maxV = v }
            }
        }
        let range = maxV - minV
        guard range > 0.02 else { return nil }

        var out = [UInt8](repeating: 0, count: targetWidth * targetHeight)
        let scaleX = srcW > 1 ? Float(srcW - 1) / Float(max(1, targetWidth - 1)) : 0
        let scaleY = srcH > 1 ? Float(srcH - 1) / Float(max(1, targetHeight - 1)) : 0

        for y in 0..<targetHeight {
            let fy = Float(y) * scaleY
            let y0 = min(srcH - 1, max(0, Int(fy)))
            let y1 = min(srcH - 1, y0 + 1)
            let ty = fy - Float(y0)
            let row0 = y0 * strideF
            let row1 = y1 * strideF

            for x in 0..<targetWidth {
                let fx = Float(x) * scaleX
                let x0 = min(srcW - 1, max(0, Int(fx)))
                let x1 = min(srcW - 1, x0 + 1)
                let tx = fx - Float(x0)

                let v00 = ptr[row0 + x0]
                let v10 = ptr[row0 + x1]
                let v01 = ptr[row1 + x0]
                let v11 = ptr[row1 + x1]
                let raw = (v00 + (v10 - v00) * tx) * (1.0 - ty) + (v01 + (v11 - v01) * tx) * ty
                let normalized = (raw - minV) / range
                let contrasted = smoothstep(0.28, 0.58, normalized)
                out[y * targetWidth + x] = UInt8((contrasted * 255.0).rounded())
            }
        }
        return out
    }

    private static func makeCenteredRadialMask(width: Int, height: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let ny = (Float(y) + 0.5) / Float(height) - 0.5
            for x in 0..<width {
                let nx = (Float(x) + 0.5) / Float(width) - 0.5
                let r = sqrt(nx * nx + ny * ny)
                let val = 1.0 - smoothstep(0.34, 0.46, r)
                out[y * width + x] = UInt8((val * 255.0).rounded())
            }
        }
        return out
    }

    @inline(__always)
    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(1.0, max(0.0, (x - edge0) / max(0.0001, edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }
}
