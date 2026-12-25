import CoreGraphics
import FloatingCharCore
import Foundation
import ImageIO
import Metal

/// Two-pass Metal ASCII renderer:
/// 1. `asciiCellCompute` runs once per ASCII cell into compact GPU-private grid textures.
/// 2. `asciiFragment` composites glyphs from a mipmapped 2D-array atlas onto the display target.
public final class ASCIIRenderer {
    private enum SourceVariant: Hashable {
        case texture2D
        case nv12Array
        case rgbaArray
    }

    private struct PipelineKey: Hashable {
        let format: MTLPixelFormat
        let variant: SourceVariant
    }

    private struct CellGridKey: Hashable {
        let columns: Int
        let rows: Int
    }

    private struct CellGridTextures {
        let colorGrid: MTLTexture
        let metaGrid: MTLTexture
    }

    public struct SourceMaskParams {
        public var sourceSlice: UInt32
        public var maskSlice0: UInt32
        public var maskSlice1: UInt32
        public var maskMode: UInt32
        public var hasMask: UInt32
        public var maskBlend: Float
        public var subjectBackdrop: Float
        public var reserved: Float
    }

    public struct ProceduralParams {
        public var presetID: UInt32
        public var time: Float
        public var aspect: Float
        public var reserved0: Float
        public var reserved1: SIMD4<Float>

        public init(presetID: UInt32, time: Float, aspect: Float) {
            self.presetID = presetID
            self.time = time
            self.aspect = aspect
            self.reserved0 = 0
            self.reserved1 = .zero
        }
    }

    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let atlasBuilder: GlyphAtlasBuilder

    private let shaderLibrary: MTLLibrary
    private let vertexFunction: MTLFunction
    private let fragmentFunctions: [SourceVariant: MTLFunction]
    private let cellComputePipelines: [SourceVariant: MTLComputePipelineState]
    private let proceduralFragmentFunction: MTLFunction
    private let proceduralComputePipeline: MTLComputePipelineState
    private var pipelineCache: [PipelineKey: MTLRenderPipelineState] = [:]
    private var proceduralPipelineCache: [MTLPixelFormat: MTLRenderPipelineState] = [:]
    private let sourceSampler: MTLSamplerState
    private let glyphSampler: MTLSamplerState
    private let dummyMaskTexture: MTLTexture

    // Lazily initialized preset resources (0 MB until user selects that preset).
    private var firebladeRenderer: Fireblade3DRenderer?
    private var animeOpenTexture: MTLTexture?
    private var animeClosedTexture: MTLTexture?

    private static let maxCachedGrids = 4
    private var cellGridCache: [CellGridKey: CellGridTextures] = [:]
    private var cellGridLRU: [CellGridKey] = []

    // Inline fast-path cache avoids locking GlyphAtlasBuilder on every animation frame.
    private var lastAtlasKey: GlyphAtlasKey?
    private var lastAtlas: GlyphAtlas?

    public static func pixelFormat(for colorDepth: ColorDepth) -> MTLPixelFormat {
        switch colorDepth {
        case .tenBit: .bgr10a2Unorm
        case .sixteenBitHDR: .rgba16Float
        case .eightBit: .bgra8Unorm
        }
    }

    /// Resolves a bundled resource safely both inside a standalone `.app` bundle
    /// (`Contents/Resources/`) and when executed directly via SwiftPM (`Bundle.module`).
    static func locateResourceURL(named name: String, extension ext: String) -> URL? {
        let filename = "\(name).\(ext)"
        if let resourceURL = Bundle.main.resourceURL {
            let candidates = [
                resourceURL.appendingPathComponent(filename),
                resourceURL.appendingPathComponent("FloatingChar_FloatingCharRenderer.bundle/Contents/Resources/\(filename)"),
                resourceURL.appendingPathComponent("FloatingChar_FloatingCharRenderer.bundle/\(filename)")
            ]
            for url in candidates where FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return Bundle.module.url(forResource: name, withExtension: ext)
    }

    static func locateShaderURL() -> URL? {
        locateResourceURL(named: "ASCIIShader", extension: "metal")
    }

    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        guard let resolvedDevice = device else {
            throw RendererError.metalDeviceUnavailable
        }
        guard let queue = resolvedDevice.makeCommandQueue() else {
            throw RendererError.pipelineCreationFailed("Failed to create MTLCommandQueue")
        }
        guard let shaderURL = Self.locateShaderURL() else {
            throw RendererError.shaderResourceMissing
        }

        let source = try String(contentsOf: shaderURL, encoding: .utf8)
        let library: MTLLibrary
        do {
            library = try resolvedDevice.makeLibrary(source: source, options: nil)
        } catch {
            throw RendererError.pipelineCreationFailed("Shader compilation failed: \(error)")
        }

        guard let vertexFunc = library.makeFunction(name: "asciiVertex"),
              let frag2D = library.makeFunction(name: "asciiFragment"),
              let fragNV12 = library.makeFunction(name: "asciiFragmentNV12"),
              let fragArray = library.makeFunction(name: "asciiFragmentArray"),
              let fragProcedural = library.makeFunction(name: "asciiFragmentProcedural"),
              let comp2D = library.makeFunction(name: "asciiCellCompute"),
              let compNV12 = library.makeFunction(name: "asciiCellComputeNV12"),
              let compArray = library.makeFunction(name: "asciiCellComputeArray"),
              let compProcedural = library.makeFunction(name: "proceduralCellCompute") else {
            throw RendererError.pipelineCreationFailed("Missing shader entry points")
        }

        let compute2D: MTLComputePipelineState
        let computeNV12: MTLComputePipelineState
        let computeArray: MTLComputePipelineState
        let computeProcedural: MTLComputePipelineState
        do {
            compute2D = try resolvedDevice.makeComputePipelineState(function: comp2D)
            computeNV12 = try resolvedDevice.makeComputePipelineState(function: compNV12)
            computeArray = try resolvedDevice.makeComputePipelineState(function: compArray)
            computeProcedural = try resolvedDevice.makeComputePipelineState(function: compProcedural)
        } catch {
            throw RendererError.pipelineCreationFailed("Compute pipeline failed: \(error)")
        }

        let sourceDesc = MTLSamplerDescriptor()
        sourceDesc.minFilter = .linear
        sourceDesc.magFilter = .linear
        sourceDesc.sAddressMode = .clampToEdge
        sourceDesc.tAddressMode = .clampToEdge
        guard let srcSampler = resolvedDevice.makeSamplerState(descriptor: sourceDesc) else {
            throw RendererError.pipelineCreationFailed("Failed to create source sampler")
        }

        let glyphDesc = MTLSamplerDescriptor()
        glyphDesc.minFilter = .linear
        glyphDesc.magFilter = .linear
        glyphDesc.mipFilter = .linear
        glyphDesc.maxAnisotropy = 4
        glyphDesc.sAddressMode = .clampToEdge
        glyphDesc.tAddressMode = .clampToEdge
        guard let glySampler = resolvedDevice.makeSamplerState(descriptor: glyphDesc) else {
            throw RendererError.pipelineCreationFailed("Failed to create glyph sampler")
        }

        self.device = resolvedDevice
        self.commandQueue = queue
        self.atlasBuilder = GlyphAtlasBuilder(device: resolvedDevice, commandQueue: queue)
        self.shaderLibrary = library
        self.vertexFunction = vertexFunc
        self.fragmentFunctions = [
            .texture2D: frag2D,
            .nv12Array: fragNV12,
            .rgbaArray: fragArray
        ]
        self.cellComputePipelines = [
            .texture2D: compute2D,
            .nv12Array: computeNV12,
            .rgbaArray: computeArray
        ]
        self.proceduralFragmentFunction = fragProcedural
        self.proceduralComputePipeline = computeProcedural
        self.sourceSampler = srcSampler
        self.glyphSampler = glySampler

        let maskDesc = MTLTextureDescriptor()
        maskDesc.textureType = .type2DArray
        maskDesc.pixelFormat = .r8Unorm
        maskDesc.width = 1
        maskDesc.height = 1
        maskDesc.arrayLength = 1
        maskDesc.usage = [.shaderRead]
        maskDesc.storageMode = .shared
        guard let fallbackMask = resolvedDevice.makeTexture(descriptor: maskDesc) else {
            throw RendererError.textureAllocationFailed
        }
        var white: UInt8 = 255
        fallbackMask.replace(
            region: MTLRegionMake2D(0, 0, 1, 1),
            mipmapLevel: 0,
            slice: 0,
            withBytes: &white,
            bytesPerRow: 1,
            bytesPerImage: 1
        )
        self.dummyMaskTexture = fallbackMask

        // Pre-warm common output formats across all source variants.
        for fmt in [MTLPixelFormat.bgr10a2Unorm, .rgba16Float, .bgra8Unorm] {
            for variant in [SourceVariant.texture2D, .nv12Array, .rgbaArray] {
                _ = try pipelineState(for: fmt, variant: variant)
            }
            _ = try proceduralPipelineState(for: fmt)
        }
    }

    private func proceduralPipelineState(for pixelFormat: MTLPixelFormat) throws -> MTLRenderPipelineState {
        if let cached = proceduralPipelineCache[pixelFormat] {
            return cached
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = proceduralFragmentFunction
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        do {
            let state = try device.makeRenderPipelineState(descriptor: descriptor)
            proceduralPipelineCache[pixelFormat] = state
            return state
        } catch {
            throw RendererError.pipelineCreationFailed("Procedural pipeline failed for \(pixelFormat): \(error)")
        }
    }

    private func pipelineState(for pixelFormat: MTLPixelFormat, variant: SourceVariant) throws -> MTLRenderPipelineState {
        let key = PipelineKey(format: pixelFormat, variant: variant)
        if let cached = pipelineCache[key] {
            return cached
        }
        guard let frag = fragmentFunctions[variant] else {
            throw RendererError.pipelineCreationFailed("Missing fragment shader for \(variant)")
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = frag
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        do {
            let state = try device.makeRenderPipelineState(descriptor: descriptor)
            pipelineCache[key] = state
            return state
        } catch {
            throw RendererError.pipelineCreationFailed("Pipeline failed for \(pixelFormat)/\(variant): \(error)")
        }
    }

    private func resolveAtlas(for key: GlyphAtlasKey) throws -> GlyphAtlas {
        if lastAtlasKey == key, let cached = lastAtlas {
            return cached
        }
        let built = try atlasBuilder.atlas(for: key)
        lastAtlasKey = key
        lastAtlas = built
        return built
    }

    private func cellGrids(columns: Int, rows: Int) throws -> CellGridTextures {
        let key = CellGridKey(columns: columns, rows: rows)
        if let existing = cellGridCache[key] {
            if let idx = cellGridLRU.firstIndex(of: key), idx != cellGridLRU.count - 1 {
                cellGridLRU.remove(at: idx)
                cellGridLRU.append(key)
            }
            return existing
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: columns,
            height: rows,
            mipmapped: false
        )
        desc.usage = [.shaderWrite, .shaderRead]
        desc.storageMode = .private

        guard let colorGrid = device.makeTexture(descriptor: desc),
              let metaGrid = device.makeTexture(descriptor: desc) else {
            throw RendererError.textureAllocationFailed
        }

        let pair = CellGridTextures(colorGrid: colorGrid, metaGrid: metaGrid)
        cellGridCache[key] = pair
        cellGridLRU.append(key)
        while cellGridLRU.count > Self.maxCachedGrids {
            let evicted = cellGridLRU.removeFirst()
            cellGridCache.removeValue(forKey: evicted)
        }
        return pair
    }

    /// Encodes the two-pass compute + render HD ASCII draw into a single `MTLCommandBuffer`.
    /// Pass `viewportRegion` and `framingViewportSize` in `.span` mode so each monitor
    /// renders its exact slice of the combined multi-display canvas.
    public func render(
        sourceTexture: MTLTexture,
        chromaTexture: MTLTexture? = nil,
        sliceIndex: Int = 0,
        sourceDisplaySize: CGSize? = nil,
        maskTexture: MTLTexture? = nil,
        maskSliceIndex: Int = 0,
        maskSliceIndex1: Int? = nil,
        maskBlend: Float = 0,
        renderPassDescriptor: MTLRenderPassDescriptor,
        drawable: MTLDrawable?,
        viewportSize: CGSize,
        backingScaleFactor: CGFloat = 2.0,
        outputPixelFormat: MTLPixelFormat = .bgr10a2Unorm,
        viewportRegion: ViewportRegion = .full,
        framingViewportSize: CGSize? = nil,
        config: ASCIIVisualConfig,
        waitUntilCompleted: Bool = false,
        completion: (@Sendable (Double) -> Void)? = nil
    ) throws {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            completion?(0)
            throw RendererError.commandBufferFailed
        }

        let variant: SourceVariant
        if sourceTexture.textureType == .type2DArray {
            variant = (chromaTexture != nil) ? .nv12Array : .rgbaArray
        } else {
            variant = .texture2D
        }

        let pipeline = try pipelineState(for: outputPixelFormat, variant: variant)
        guard let computePipeline = cellComputePipelines[variant] else {
            completion?(0)
            throw RendererError.pipelineCreationFailed("Missing compute pipeline for \(variant)")
        }
        let scale = max(1.0, Double(backingScaleFactor))
        let cellPixelWidth = max(2.0, config.cellWidth * scale)
        let metrics = ASCIIGridCalculator.gridMetrics(
            viewportSize: viewportSize,
            cellWidth: cellPixelWidth
        )
        let effectiveCellSize = CGSize(width: cellPixelWidth, height: cellPixelWidth * ASCIIGridCalculator.defaultCellAspectRatio)
        let columns = max(1, Int(ceil(Double(metrics.viewportSize.width) / Double(effectiveCellSize.width))))
        let rows = max(1, Int(ceil(Double(metrics.viewportSize.height) / Double(effectiveCellSize.height))))

        let atlasKey = GlyphAtlasKey(
            characters: config.ramp.characters,
            fontName: config.fontName
        )
        let atlas = try resolveAtlas(for: atlasKey)
        let grids = try cellGrids(columns: columns, rows: rows)

        let sourceSize = sourceDisplaySize ?? CGSize(width: sourceTexture.width, height: sourceTexture.height)
        let uvTransform = ASCIIGridCalculator.uvTransform(
            sourceSize: sourceSize,
            viewportSize: framingViewportSize ?? metrics.viewportSize,
            mode: config.scalingMode
        )

        var uniforms = ASCIIUniforms(
            viewportSize: metrics.viewportSize,
            cellSize: effectiveCellSize,
            uvTransform: uvTransform,
            viewportRegion: viewportRegion,
            glyphCount: atlas.glyphCount,
            config: config
        )
        let clampedSourceSlice = UInt32(max(0, min(sliceIndex, max(0, sourceTexture.arrayLength - 1))))
        let clampedMaskSlice0: UInt32
        let clampedMaskSlice1: UInt32
        let boundMask: MTLTexture
        let hasMask: UInt32
        let effectiveBlend: Float
        if let maskTexture, maskTexture.textureType == .type2DArray {
            let maxMaskIdx = max(0, maskTexture.arrayLength - 1)
            boundMask = maskTexture
            clampedMaskSlice0 = UInt32(max(0, min(maskSliceIndex, maxMaskIdx)))
            clampedMaskSlice1 = UInt32(max(0, min(maskSliceIndex1 ?? maskSliceIndex, maxMaskIdx)))
            effectiveBlend = clampedMaskSlice0 == clampedMaskSlice1 ? 0 : min(1, max(0, maskBlend))
            hasMask = 1
        } else {
            boundMask = dummyMaskTexture
            clampedMaskSlice0 = 0
            clampedMaskSlice1 = 0
            effectiveBlend = 0
            hasMask = 0
        }
        var maskParams = SourceMaskParams(
            sourceSlice: clampedSourceSlice,
            maskSlice0: clampedMaskSlice0,
            maskSlice1: clampedMaskSlice1,
            maskMode: config.maskMode.shaderCode,
            hasMask: hasMask,
            maskBlend: effectiveBlend,
            subjectBackdrop: Float(config.subjectBackdrop),
            reserved: 0
        )

        // Pass 1: Compute per-cell luminance, mask, glyph index, foreground color, and underlay.
        guard let computeEncoder = commandBuffer.makeComputeCommandEncoder() else {
            completion?(0)
            throw RendererError.commandBufferFailed
        }
        computeEncoder.setComputePipelineState(computePipeline)
        computeEncoder.setTexture(sourceTexture, index: 0)
        computeEncoder.setTexture(grids.colorGrid, index: 1)
        computeEncoder.setTexture(grids.metaGrid, index: 2)
        if variant == .nv12Array, let chromaTexture {
            computeEncoder.setTexture(chromaTexture, index: 3)
        }
        computeEncoder.setTexture(boundMask, index: 4)
        computeEncoder.setSamplerState(sourceSampler, index: 0)
        computeEncoder.setBytes(&uniforms, length: MemoryLayout<ASCIIUniforms>.stride, index: 0)
        computeEncoder.setBytes(&maskParams, length: MemoryLayout<SourceMaskParams>.stride, index: 1)
        let threadsPerGroup = MTLSize(width: 8, height: 8, depth: 1)
        let threadgroups = MTLSize(
            width: (columns + 7) / 8,
            height: (rows + 7) / 8,
            depth: 1
        )
        computeEncoder.dispatchThreadgroups(threadgroups, threadsPerThreadgroup: threadsPerGroup)
        computeEncoder.endEncoding()

        // Pass 2: Composite glyph atlas slices onto the target drawable.
        guard let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            completion?(0)
            throw RendererError.commandBufferFailed
        }
        renderEncoder.setRenderPipelineState(pipeline)
        renderEncoder.setFragmentTexture(sourceTexture, index: 0)
        renderEncoder.setFragmentTexture(atlas.texture, index: 1)
        renderEncoder.setFragmentTexture(grids.colorGrid, index: 2)
        renderEncoder.setFragmentTexture(grids.metaGrid, index: 3)
        if variant == .nv12Array, let chromaTexture {
            renderEncoder.setFragmentTexture(chromaTexture, index: 4)
        }
        renderEncoder.setFragmentTexture(boundMask, index: 5)
        renderEncoder.setFragmentSamplerState(sourceSampler, index: 0)
        renderEncoder.setFragmentSamplerState(glyphSampler, index: 1)
        renderEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<ASCIIUniforms>.stride, index: 0)
        renderEncoder.setFragmentBytes(&maskParams, length: MemoryLayout<SourceMaskParams>.stride, index: 1)
        renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        renderEncoder.endEncoding()

        if let completion {
            commandBuffer.addCompletedHandler { cb in
                let ms = (cb.gpuEndTime > cb.gpuStartTime && cb.gpuStartTime >= 0)
                    ? (cb.gpuEndTime - cb.gpuStartTime) * 1000.0
                    : 0
                completion(ms)
            }
        }
        if let drawable {
            commandBuffer.present(drawable)
        }
        commandBuffer.commit()

        if waitUntilCompleted {
            commandBuffer.waitUntilCompleted()
            if commandBuffer.status == .error {
                throw RendererError.commandBufferFailed
            }
        }
    }

    /// Renders headlessly into a shared-memory `MTLTexture` for automated GPU snapshot tests.
    public func renderOffscreen(
        sourceTexture: MTLTexture,
        chromaTexture: MTLTexture? = nil,
        sliceIndex: Int = 0,
        sourceDisplaySize: CGSize? = nil,
        maskTexture: MTLTexture? = nil,
        maskSliceIndex: Int = 0,
        maskSliceIndex1: Int? = nil,
        maskBlend: Float = 0,
        outputSize: CGSize,
        backingScaleFactor: CGFloat = 1.0,
        pixelFormat: MTLPixelFormat? = nil,
        viewportRegion: ViewportRegion = .full,
        framingViewportSize: CGSize? = nil,
        config: ASCIIVisualConfig
    ) throws -> MTLTexture {
        let width = max(1, Int(outputSize.width.rounded()))
        let height = max(1, Int(outputSize.height.rounded()))
        let targetFormat = pixelFormat ?? Self.pixelFormat(for: config.colorDepth)

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: targetFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared

        guard let target = device.makeTexture(descriptor: descriptor) else {
            throw RendererError.textureAllocationFailed
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(
            red: config.backgroundColor.red,
            green: config.backgroundColor.green,
            blue: config.backgroundColor.blue,
            alpha: 1
        )

        try render(
            sourceTexture: sourceTexture,
            chromaTexture: chromaTexture,
            sliceIndex: sliceIndex,
            sourceDisplaySize: sourceDisplaySize,
            maskTexture: maskTexture,
            maskSliceIndex: maskSliceIndex,
            maskSliceIndex1: maskSliceIndex1,
            maskBlend: maskBlend,
            renderPassDescriptor: pass,
            drawable: nil,
            viewportSize: CGSize(width: width, height: height),
            backingScaleFactor: backingScaleFactor,
            outputPixelFormat: targetFormat,
            viewportRegion: viewportRegion,
            framingViewportSize: framingViewportSize,
            config: config,
            waitUntilCompleted: true
        )
        return target
    }

    private func loadBundledPNGTexture(named name: String) throws -> MTLTexture {
        guard let url = Self.locateResourceURL(named: name, extension: "png"),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw RendererError.shaderResourceMissing
        }
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw RendererError.textureAllocationFailed
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw RendererError.textureAllocationFailed
        }
        tex.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: bytesPerRow
        )
        return tex
    }

    private func resolveAnimeTextures() throws -> (open: MTLTexture, closed: MTLTexture) {
        if let open = animeOpenTexture, let closed = animeClosedTexture {
            return (open, closed)
        }
        let open = try loadBundledPNGTexture(named: "anime_open")
        let closed = try loadBundledPNGTexture(named: "anime_closed")
        self.animeOpenTexture = open
        self.animeClosedTexture = closed
        return (open, closed)
    }

    private func resolveFirebladeRenderer() throws -> Fireblade3DRenderer {
        if let existing = firebladeRenderer {
            return existing
        }
        let created = try Fireblade3DRenderer(device: device, library: shaderLibrary)
        self.firebladeRenderer = created
        return created
    }

    /// Encodes a built-in wallpaper preset (`sakuraTree`, `animeGirl`, `aurora`, or `hondaFireblade`)
    /// directly onto the target drawable on a pure `#000000` black background.
    public func renderProcedural(
        preset: BuiltInWallpaperPreset,
        time: Double,
        renderPassDescriptor: MTLRenderPassDescriptor,
        drawable: MTLDrawable?,
        viewportSize: CGSize,
        backingScaleFactor: CGFloat = 2.0,
        outputPixelFormat: MTLPixelFormat = .bgr10a2Unorm,
        viewportRegion: ViewportRegion = .full,
        framingViewportSize: CGSize? = nil,
        config: ASCIIVisualConfig,
        waitUntilCompleted: Bool = false,
        completion: (@Sendable (Double) -> Void)? = nil
    ) throws {
        // Pure-black background & zero colored underlay across every built-in preset.
        var pureConfig = config
        pureConfig.backgroundBleed = 0
        pureConfig.maskMode = .full
        pureConfig.backgroundColor = .black

        if preset == .animeGirl {
            let textures = try resolveAnimeTextures()
            let isBlinking = BuiltInWallpaperPreset.animeBlinkClosedFactor(at: time) >= 0.5
            try render(
                sourceTexture: isBlinking ? textures.closed : textures.open,
                renderPassDescriptor: renderPassDescriptor,
                drawable: drawable,
                viewportSize: viewportSize,
                backingScaleFactor: backingScaleFactor,
                outputPixelFormat: outputPixelFormat,
                viewportRegion: viewportRegion,
                framingViewportSize: framingViewportSize,
                config: pureConfig,
                waitUntilCompleted: waitUntilCompleted,
                completion: completion
            )
            return
        }

        if preset == .hondaFireblade {
            let bikeRenderer = try resolveFirebladeRenderer()
            guard let preCB = commandQueue.makeCommandBuffer() else {
                completion?(0)
                throw RendererError.commandBufferFailed
            }
            let bikeTexture = try bikeRenderer.encode(into: preCB, time: time)
            preCB.commit()

            try render(
                sourceTexture: bikeTexture,
                renderPassDescriptor: renderPassDescriptor,
                drawable: drawable,
                viewportSize: viewportSize,
                backingScaleFactor: backingScaleFactor,
                outputPixelFormat: outputPixelFormat,
                viewportRegion: viewportRegion,
                framingViewportSize: framingViewportSize,
                config: pureConfig,
                waitUntilCompleted: waitUntilCompleted,
                completion: completion
            )
            return
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            completion?(0)
            throw RendererError.commandBufferFailed
        }

        let pipeline = try proceduralPipelineState(for: outputPixelFormat)
        let scale = max(1.0, Double(backingScaleFactor))
        let cellPixelWidth = max(2.0, pureConfig.cellWidth * scale)
        let metrics = ASCIIGridCalculator.gridMetrics(
            viewportSize: viewportSize,
            cellWidth: cellPixelWidth
        )
        let effectiveCellSize = CGSize(
            width: cellPixelWidth,
            height: cellPixelWidth * ASCIIGridCalculator.defaultCellAspectRatio
        )
        let columns = max(1, Int(ceil(Double(metrics.viewportSize.width) / Double(effectiveCellSize.width))))
        let rows = max(1, Int(ceil(Double(metrics.viewportSize.height) / Double(effectiveCellSize.height))))

        let atlasKey = GlyphAtlasKey(
            characters: BuiltInWallpaperPreset.proceduralGlyphRamp,
            fontName: pureConfig.fontName
        )
        let atlas = try resolveAtlas(for: atlasKey)
        let grids = try cellGrids(columns: columns, rows: rows)

        let framingSize = framingViewportSize ?? metrics.viewportSize
        let aspect = Float(max(0.25, framingSize.width / max(1.0, framingSize.height)))

        var uniforms = ASCIIUniforms(
            viewportSize: metrics.viewportSize,
            cellSize: effectiveCellSize,
            uvTransform: UVTransform(scaleX: 1, scaleY: 1),
            viewportRegion: viewportRegion,
            glyphCount: atlas.glyphCount,
            config: pureConfig
        )
        var procParams = ProceduralParams(
            presetID: preset.shaderID,
            time: Float(max(0, time)),
            aspect: aspect
        )

        guard let computeEncoder = commandBuffer.makeComputeCommandEncoder() else {
            completion?(0)
            throw RendererError.commandBufferFailed
        }
        computeEncoder.setComputePipelineState(proceduralComputePipeline)
        computeEncoder.setTexture(grids.colorGrid, index: 0)
        computeEncoder.setTexture(grids.metaGrid, index: 1)
        computeEncoder.setBytes(&uniforms, length: MemoryLayout<ASCIIUniforms>.stride, index: 0)
        computeEncoder.setBytes(&procParams, length: MemoryLayout<ProceduralParams>.stride, index: 1)
        let threadsPerGroup = MTLSize(width: 8, height: 8, depth: 1)
        let threadgroups = MTLSize(
            width: (columns + 7) / 8,
            height: (rows + 7) / 8,
            depth: 1
        )
        computeEncoder.dispatchThreadgroups(threadgroups, threadsPerThreadgroup: threadsPerGroup)
        computeEncoder.endEncoding()

        guard let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            completion?(0)
            throw RendererError.commandBufferFailed
        }
        renderEncoder.setRenderPipelineState(pipeline)
        renderEncoder.setFragmentTexture(atlas.texture, index: 1)
        renderEncoder.setFragmentTexture(grids.colorGrid, index: 2)
        renderEncoder.setFragmentTexture(grids.metaGrid, index: 3)
        renderEncoder.setFragmentSamplerState(glyphSampler, index: 1)
        renderEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<ASCIIUniforms>.stride, index: 0)
        renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        renderEncoder.endEncoding()

        if let completion {
            commandBuffer.addCompletedHandler { cb in
                let ms = (cb.gpuEndTime > cb.gpuStartTime && cb.gpuStartTime >= 0)
                    ? (cb.gpuEndTime - cb.gpuStartTime) * 1000.0
                    : 0
                completion(ms)
            }
        }
        if let drawable {
            commandBuffer.present(drawable)
        }
        commandBuffer.commit()

        if waitUntilCompleted {
            commandBuffer.waitUntilCompleted()
            if commandBuffer.status == .error {
                throw RendererError.commandBufferFailed
            }
        }
    }

    /// Renders a procedural preset headlessly into a shared-memory `MTLTexture` for tests,
    /// preview snapshots, and Lock Screen wallpaper sync.
    public func renderProceduralOffscreen(
        preset: BuiltInWallpaperPreset,
        time: Double,
        outputSize: CGSize,
        backingScaleFactor: CGFloat = 1.0,
        pixelFormat: MTLPixelFormat? = nil,
        viewportRegion: ViewportRegion = .full,
        framingViewportSize: CGSize? = nil,
        config: ASCIIVisualConfig
    ) throws -> MTLTexture {
        let width = max(1, Int(outputSize.width.rounded()))
        let height = max(1, Int(outputSize.height.rounded()))
        let targetFormat = pixelFormat ?? Self.pixelFormat(for: config.colorDepth)

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: targetFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared

        guard let target = device.makeTexture(descriptor: descriptor) else {
            throw RendererError.textureAllocationFailed
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(
            red: config.backgroundColor.red,
            green: config.backgroundColor.green,
            blue: config.backgroundColor.blue,
            alpha: 1
        )

        try renderProcedural(
            preset: preset,
            time: time,
            renderPassDescriptor: pass,
            drawable: nil,
            viewportSize: CGSize(width: width, height: height),
            backingScaleFactor: backingScaleFactor,
            outputPixelFormat: targetFormat,
            viewportRegion: viewportRegion,
            framingViewportSize: framingViewportSize,
            config: config,
            waitUntilCompleted: true
        )
        return target
    }
}
