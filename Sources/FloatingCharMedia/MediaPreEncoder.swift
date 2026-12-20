import AVFoundation
import CoreGraphics
import CoreVideo
import FloatingCharCore
import Foundation
import ImageIO
import Metal

/// Pre-encodes videos and animated GIFs into compact GPU-private `RAMFrameBank` textures
/// so live replay runs with zero active video/GIF decoders and minimal CPU/energy use.
public enum MediaPreEncoder {
    private static let blitBatchSize = 24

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
            bytesPerPixel: 4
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
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: plan.width,
            kCVPixelBufferHeightKey as String: plan.height,
            kCVPixelBufferMetalCompatibilityKey as String: true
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

        let privateDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: plan.width,
            height: plan.height,
            mipmapped: false
        )
        privateDesc.usage = [.shaderRead]
        privateDesc.storageMode = .private

        var privateTextures: [MTLTexture] = []
        privateTextures.reserveCapacity(plan.estimatedFrameCount)
        var frameDurations: [TimeInterval] = []
        frameDurations.reserveCapacity(plan.estimatedFrameCount)

        let nominalFrameDuration = 1.0 / plan.effectiveFPS
        let maxAllowedBytes = budgetMB * 1024 * 1024
        var totalBytes = 0

        var pendingBatch: [(source: CVMetalTexture, dest: MTLTexture)] = []
        pendingBatch.reserveCapacity(blitBatchSize)

        var decodedIndex = 0
        var lastReportTime = CFAbsoluteTimeGetCurrent()

        func flushBatch() throws {
            guard !pendingBatch.isEmpty else { return }
            guard let cb = queue.makeCommandBuffer(),
                  let blit = cb.makeBlitCommandEncoder() else {
                pendingBatch.removeAll(keepingCapacity: true)
                throw MediaError.metalAllocationFailed
            }
            for item in pendingBatch {
                if let srcTex = CVMetalTextureGetTexture(item.source) {
                    blit.copy(from: srcTex, to: item.dest)
                }
            }
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            pendingBatch.removeAll(keepingCapacity: true)
            CVMetalTextureCacheFlush(cache, 0)
        }

        while let sampleBuffer = output.copyNextSampleBuffer() {
            if isCancelled?() == true {
                pendingBatch.removeAll()
                return nil
            }

            let keepFrame = (decodedIndex % plan.frameStride == 0)
            decodedIndex += 1
            guard keepFrame, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                continue
            }

            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            guard w > 0, h > 0 else { continue }

            let nextFrameBytes = w * h * 4
            if totalBytes + nextFrameBytes > maxAllowedBytes {
                break
            }

            var cvTex: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                cache,
                pixelBuffer,
                nil,
                .bgra8Unorm,
                w,
                h,
                0,
                &cvTex
            )
            guard status == kCVReturnSuccess, let createdCVTex = cvTex else { continue }

            let destDesc: MTLTextureDescriptor
            if w == plan.width && h == plan.height {
                destDesc = privateDesc
            } else {
                let adjusted = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: w,
                    height: h,
                    mipmapped: false
                )
                adjusted.usage = [.shaderRead]
                adjusted.storageMode = .private
                destDesc = adjusted
            }

            guard let destTex = device.makeTexture(descriptor: destDesc) else {
                throw MediaError.metalAllocationFailed
            }

            privateTextures.append(destTex)
            frameDurations.append(nominalFrameDuration)
            totalBytes += nextFrameBytes
            pendingBatch.append((createdCVTex, destTex))

            if pendingBatch.count >= blitBatchSize {
                try flushBatch()
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastReportTime >= 0.08 {
                    lastReportTime = now
                    let progress = min(0.99, Double(privateTextures.count) / Double(max(1, plan.estimatedFrameCount)))
                    onProgress?(progress)
                }
                await Task.yield()
            }
        }

        try flushBatch()
        guard isCancelled?() != true, !privateTextures.isEmpty else {
            return nil
        }

        onProgress?(1.0)
        return RAMFrameBank(
            textures: privateTextures,
            frameDurations: frameDurations,
            nativeFPS: plan.effectiveFPS,
            frameSize: CGSize(width: privateTextures[0].width, height: privateTextures[0].height),
            memoryBytes: totalBytes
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
            bytesPerPixel: 4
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

        let privateDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        privateDesc.usage = [.shaderRead]
        privateDesc.storageMode = .private

        var privateTextures: [MTLTexture] = []
        privateTextures.reserveCapacity(count)
        var pendingBatch: [(source: MTLTexture, dest: MTLTexture)] = []
        pendingBatch.reserveCapacity(poolCount)

        func flushBatch() throws {
            guard !pendingBatch.isEmpty else { return }
            guard let cb = queue.makeCommandBuffer(),
                  let blit = cb.makeBlitCommandEncoder() else {
                pendingBatch.removeAll(keepingCapacity: true)
                throw MediaError.metalAllocationFailed
            }
            for item in pendingBatch {
                blit.copy(from: item.source, to: item.dest)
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
            guard let image = CGImageSourceCreateImageAtIndex(imageSource, index, frameOptions as CFDictionary) else {
                throw MediaError.corruptMedia("Unable to decode GIF frame \(index).")
            }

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

            guard let destTex = device.makeTexture(descriptor: privateDesc) else {
                throw MediaError.metalAllocationFailed
            }
            privateTextures.append(destTex)
            pendingBatch.append((stagingTex, destTex))

            if pendingBatch.count >= poolCount {
                try flushBatch()
                onProgress?(min(0.99, Double(privateTextures.count) / Double(count)))
                await Task.yield()
            }
        }

        try flushBatch()
        guard isCancelled?() != true, !privateTextures.isEmpty else { return nil }

        let totalBytes = privateTextures.count * width * height * 4
        onProgress?(1.0)
        return RAMFrameBank(
            textures: privateTextures,
            frameDurations: delays,
            nativeFPS: avgFPS,
            frameSize: CGSize(width: width, height: height),
            memoryBytes: totalBytes
        )
    }
}
