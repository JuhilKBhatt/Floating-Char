import AVFoundation
import CoreGraphics
import CoreVideo
import FloatingCharCore
import Foundation
import ImageIO
import Metal

/// Pre-encodes videos (as compact NV12 1.5 B/px `type2DArray` planes) and animated GIFs
/// (as RGBA8 `type2DArray` slices) into GPU-private `RAMFrameBank` textures so replay runs
/// with zero active decoders and stays strictly within a low-RAM budget.
public enum MediaPreEncoder {
    /// Small batch keeps transient `CVPixelBuffer` / `IOSurface` spike minimal during bake.
    private static let blitBatchSize = 4

    public static func encodeVideo(
        url: URL,
        device: MTLDevice,
        maxPlaybackFPS: Double,
        budgetMB: Int,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) async throws -> RAMFrameBank? {
        guard budgetMB > 0 else { return nil }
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

        let isRotated = abs(preferredTransform.b) > 0.5 || abs(preferredTransform.c) > 0.5
        let displaySize = naturalSize.applying(preferredTransform)
        let uprightWidth = max(0, Int(abs(displaySize.width).rounded()))
        let uprightHeight = max(0, Int(abs(displaySize.height).rounded()))

        guard let plan = RAMFrameBankPlanner.planVideo(
            naturalWidth: uprightWidth,
            naturalHeight: uprightHeight,
            durationSeconds: rawDuration,
            nominalFPS: nominalFPS,
            maxPlaybackFPS: maxPlaybackFPS,
            budgetMB: budgetMB,
            bytesPerPixel: RAMFrameBankPlanner.nv12BytesPerPixel
        ) else {
            return nil
        }

        guard isCancelled?() != true else { return nil }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw MediaError.corruptMedia(error.localizedDescription)
        }

        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey as String: plan.width,
            kCVPixelBufferHeightKey as String: plan.height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]

        let output: AVAssetReaderOutput
        if isRotated {
            let comp = AVMutableVideoComposition()
            comp.renderSize = CGSize(width: plan.width, height: plan.height)
            comp.frameDuration = CMTime(value: 1, timescale: max(1, Int32(nominalFPS.rounded())))
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: max(rawDuration, 0.1), preferredTimescale: 600))
            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
            let scaleX = CGFloat(plan.width) / max(1, abs(displaySize.width))
            let scaleY = CGFloat(plan.height) / max(1, abs(displaySize.height))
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
            throw MediaError.corruptMedia("Unable to attach video reader output.")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw MediaError.corruptMedia(reader.error?.localizedDescription ?? "Failed to start AVAssetReader.")
        }

        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        var textureCache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache) == kCVReturnSuccess,
              let cache = textureCache else {
            throw MediaError.metalAllocationFailed
        }
        defer {
            CVMetalTextureCacheFlush(cache, 0)
        }

        let maxSlices = min(RAMFrameBankPlanner.maxArraySlices, max(1, plan.estimatedFrameCount))
        let chromaW = max(1, plan.width / 2)
        let chromaH = max(1, plan.height / 2)

        let yDesc = MTLTextureDescriptor()
        yDesc.textureType = .type2DArray
        yDesc.pixelFormat = .r8Unorm
        yDesc.width = plan.width
        yDesc.height = plan.height
        yDesc.arrayLength = maxSlices
        yDesc.usage = [.shaderRead]
        yDesc.storageMode = .private

        let cbcrDesc = MTLTextureDescriptor()
        cbcrDesc.textureType = .type2DArray
        cbcrDesc.pixelFormat = .rg8Unorm
        cbcrDesc.width = chromaW
        cbcrDesc.height = chromaH
        cbcrDesc.arrayLength = maxSlices
        cbcrDesc.usage = [.shaderRead]
        cbcrDesc.storageMode = .private

        guard let yArray = device.makeTexture(descriptor: yDesc),
              let cbcrArray = device.makeTexture(descriptor: cbcrDesc) else {
            throw MediaError.metalAllocationFailed
        }

        var frameDurations: [TimeInterval] = []
        frameDurations.reserveCapacity(maxSlices)
        let nominalFrameDuration = 1.0 / plan.effectiveFPS

        var pendingBatch: [(yCV: CVMetalTexture, cbcrCV: CVMetalTexture, slice: Int)] = []
        pendingBatch.reserveCapacity(blitBatchSize)

        var decodedIndex = 0
        var writtenCount = 0
        var lastReportTime = CFAbsoluteTimeGetCurrent()

        func flushBatch() throws {
            guard !pendingBatch.isEmpty else { return }
            guard let cb = queue.makeCommandBuffer(),
                  let blit = cb.makeBlitCommandEncoder() else {
                pendingBatch.removeAll(keepingCapacity: true)
                throw MediaError.metalAllocationFailed
            }
            let origin = MTLOrigin(x: 0, y: 0, z: 0)
            for item in pendingBatch {
                if let srcY = CVMetalTextureGetTexture(item.yCV),
                   let srcCbCr = CVMetalTextureGetTexture(item.cbcrCV) {
                    let ySize = MTLSize(width: min(srcY.width, plan.width), height: min(srcY.height, plan.height), depth: 1)
                    let cSize = MTLSize(width: min(srcCbCr.width, chromaW), height: min(srcCbCr.height, chromaH), depth: 1)
                    blit.copy(from: srcY, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: ySize, to: yArray, destinationSlice: item.slice, destinationLevel: 0, destinationOrigin: origin)
                    blit.copy(from: srcCbCr, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: cSize, to: cbcrArray, destinationSlice: item.slice, destinationLevel: 0, destinationOrigin: origin)
                }
            }
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            pendingBatch.removeAll(keepingCapacity: true)
            CVMetalTextureCacheFlush(cache, 0)
        }

        var reachedEOF = false
        while !reachedEOF && writtenCount < maxSlices {
            if isCancelled?() == true {
                pendingBatch.removeAll()
                return nil
            }

            var flushedThisIteration = false
            var encodeError: Error?
            autoreleasepool {
                guard let sampleBuffer = output.copyNextSampleBuffer() else {
                    reachedEOF = true
                    return
                }
                let keepFrame = (decodedIndex % plan.frameStride == 0)
                decodedIndex += 1
                guard keepFrame, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                    return
                }

                let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
                guard planeCount >= 2 else { return }

                let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
                let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
                let cW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
                let cH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
                guard yW > 0, yH > 0, cW > 0, cH > 0 else { return }

                var yCV: CVMetalTexture?
                var cbcrCV: CVMetalTexture?
                let yStatus = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, yW, yH, 0, &yCV)
                let cStatus = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .rg8Unorm, cW, cH, 1, &cbcrCV)
                guard yStatus == kCVReturnSuccess, cStatus == kCVReturnSuccess,
                      let createdY = yCV, let createdCbCr = cbcrCV else {
                    return
                }

                let slice = writtenCount
                writtenCount += 1
                frameDurations.append(nominalFrameDuration)
                pendingBatch.append((createdY, createdCbCr, slice))

                if pendingBatch.count >= blitBatchSize {
                    do {
                        try flushBatch()
                        flushedThisIteration = true
                    } catch {
                        encodeError = error
                    }
                }
            }
            if let encodeError { throw encodeError }

            if flushedThisIteration {
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastReportTime >= 0.08 {
                    lastReportTime = now
                    onProgress?(min(0.99, Double(writtenCount) / Double(max(1, maxSlices))))
                }
                await Task.yield()
            }
        }

        try flushBatch()
        guard isCancelled?() != true, writtenCount > 0 else {
            return nil
        }

        let allocatedBytes = maxSlices * (plan.width * plan.height + chromaW * chromaH * 2)
        onProgress?(1.0)
        return RAMFrameBank(
            primaryTexture: yArray,
            chromaTexture: cbcrArray,
            frameDurations: frameDurations,
            nativeFPS: plan.effectiveFPS,
            frameSize: CGSize(width: plan.width, height: plan.height),
            displayAspectSize: CGSize(width: uprightWidth, height: uprightHeight),
            memoryBytes: allocatedBytes
        )
    }

    public static func encodeGIF(
        url: URL,
        device: MTLDevice,
        budgetMB: Int,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) async throws -> RAMFrameBank? {
        guard budgetMB > 0 else { return nil }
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

        let count = CGImageSourceGetCount(imageSource)
        guard count > 0 else {
            throw MediaError.corruptMedia("GIF contains no frames.")
        }

        guard let firstProps = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
              let srcW = firstProps[kCGImagePropertyPixelWidth] as? Int,
              let srcH = firstProps[kCGImagePropertyPixelHeight] as? Int,
              srcW > 0, srcH > 0 else {
            throw MediaError.zeroDimensions
        }

        var delays: [TimeInterval] = []
        delays.reserveCapacity(count)
        for index in 0..<count {
            let props = CGImageSourceCopyPropertiesAtIndex(imageSource, index, nil) as? [CFString: Any]
            let gifDict = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let unclamped = (gifDict?[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)?.doubleValue
            let clamped = (gifDict?[kCGImagePropertyGIFDelayTime] as? NSNumber)?.doubleValue
            delays.append(GIFTiming.normalizedDelay(unclampedDelay: unclamped, clampedDelay: clamped))
        }

        let totalDuration = delays.reduce(0, +)
        let avgFPS = totalDuration > 0 ? Double(count) / totalDuration : 15.0

        guard let plan = RAMFrameBankPlanner.planGIF(
            width: srcW,
            height: srcH,
            frameCount: count,
            averageFPS: avgFPS,
            budgetMB: budgetMB,
            bytesPerPixel: RAMFrameBankPlanner.rgbaBytesPerPixel
        ) else {
            return nil
        }

        let width = plan.width
        let height = plan.height
        let bytesPerRow = width * 4
        var stagingBuffer = [UInt8](repeating: 0, count: bytesPerRow * height)

        let stagingDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        stagingDesc.usage = [.shaderRead]
        stagingDesc.storageMode = .shared

        let poolCount = min(blitBatchSize, count)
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
        arrayDesc.pixelFormat = .rgba8Unorm
        arrayDesc.width = width
        arrayDesc.height = height
        arrayDesc.arrayLength = count
        arrayDesc.usage = [.shaderRead]
        arrayDesc.storageMode = .private

        guard let destArray = device.makeTexture(descriptor: arrayDesc) else {
            throw MediaError.metalAllocationFailed
        }

        var pendingBatch: [(source: MTLTexture, slice: Int)] = []
        pendingBatch.reserveCapacity(poolCount)
        let origin = MTLOrigin(x: 0, y: 0, z: 0)
        let copySize = MTLSize(width: width, height: height, depth: 1)

        func flushBatch() throws {
            guard !pendingBatch.isEmpty else { return }
            guard let cb = queue.makeCommandBuffer(),
                  let blit = cb.makeBlitCommandEncoder() else {
                pendingBatch.removeAll(keepingCapacity: true)
                throw MediaError.metalAllocationFailed
            }
            for item in pendingBatch {
                blit.copy(from: item.source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: copySize, to: destArray, destinationSlice: item.slice, destinationLevel: 0, destinationOrigin: origin)
            }
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            pendingBatch.removeAll(keepingCapacity: true)
        }

        let frameOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        for index in 0..<count {
            if isCancelled?() == true {
                pendingBatch.removeAll()
                return nil
            }
            var frameError: Error?
            var flushed = false
            autoreleasepool {
                guard let image = CGImageSourceCreateImageAtIndex(imageSource, index, frameOptions as CFDictionary) else {
                    frameError = MediaError.corruptMedia("Unable to decode GIF frame \(index).")
                    return
                }
                do {
                    try StaticPhotoLoader.drawRGBA(
                        image: image,
                        into: &stagingBuffer,
                        width: width,
                        height: height,
                        bytesPerRow: bytesPerRow,
                        useDisplayP3: true
                    )
                    let stagingTex = stagingPool[pendingBatch.count]
                    stagingBuffer.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        stagingTex.replace(
                            region: MTLRegionMake2D(0, 0, width, height),
                            mipmapLevel: 0,
                            withBytes: base,
                            bytesPerRow: bytesPerRow
                        )
                    }
                    pendingBatch.append((stagingTex, index))
                    if pendingBatch.count >= poolCount {
                        try flushBatch()
                        flushed = true
                    }
                } catch {
                    frameError = error
                }
            }
            if let frameError { throw frameError }
            if flushed {
                onProgress?(min(0.99, Double(index + 1) / Double(count)))
                await Task.yield()
            }
        }

        try flushBatch()
        guard isCancelled?() != true else { return nil }

        let totalBytes = count * width * height * 4
        onProgress?(1.0)
        return RAMFrameBank(
            primaryTexture: destArray,
            chromaTexture: nil,
            frameDurations: delays,
            nativeFPS: avgFPS,
            frameSize: CGSize(width: width, height: height),
            memoryBytes: totalBytes
        )
    }
}
