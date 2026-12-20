import CoreGraphics
import FloatingCharCore
import Foundation
import Metal

/// Two-pass Metal ASCII renderer:
/// 1. `asciiCellCompute` runs once per ASCII cell into compact GPU-private grid textures.
/// 2. `asciiFragment` composites glyphs from a mipmapped 2D-array atlas onto the display target.
public final class ASCIIRenderer {
    private struct CellGridKey: Hashable {
        let columns: Int
        let rows: Int
    }

    private struct CellGridTextures {
        let colorGrid: MTLTexture
        let metaGrid: MTLTexture
    }

    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let atlasBuilder: GlyphAtlasBuilder

    private let vertexFunction: MTLFunction
    private let fragmentFunction: MTLFunction
    private let cellComputePipeline: MTLComputePipelineState
    private var pipelineCache: [MTLPixelFormat: MTLRenderPipelineState] = [:]
    private let sourceSampler: MTLSamplerState
    private let glyphSampler: MTLSamplerState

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

    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        guard let resolvedDevice = device else {
            throw RendererError.metalDeviceUnavailable
        }
        guard let queue = resolvedDevice.makeCommandQueue() else {
            throw RendererError.pipelineCreationFailed("Failed to create MTLCommandQueue")
        }
        guard let shaderURL = Bundle.module.url(forResource: "ASCIIShader", withExtension: "metal") else {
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
              let fragmentFunc = library.makeFunction(name: "asciiFragment"),
              let computeFunc = library.makeFunction(name: "asciiCellCompute") else {
            throw RendererError.pipelineCreationFailed("Missing shader entry points")
        }

        let computeState: MTLComputePipelineState
        do {
            computeState = try resolvedDevice.makeComputePipelineState(function: computeFunc)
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
        self.vertexFunction = vertexFunc
        self.fragmentFunction = fragmentFunc
        self.cellComputePipeline = computeState
        self.sourceSampler = srcSampler
        self.glyphSampler = glySampler

        // Pre-warm common output formats.
        for fmt in [MTLPixelFormat.bgr10a2Unorm, .rgba16Float, .bgra8Unorm] {
            _ = try pipelineState(for: fmt)
        }
    }

    private func pipelineState(for pixelFormat: MTLPixelFormat) throws -> MTLRenderPipelineState {
        if let cached = pipelineCache[pixelFormat] {
            return cached
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = fragmentFunction
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        do {
            let state = try device.makeRenderPipelineState(descriptor: descriptor)
            pipelineCache[pixelFormat] = state
            return state
        } catch {
            throw RendererError.pipelineCreationFailed("Pipeline failed for \(pixelFormat): \(error)")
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

        let pipeline = try pipelineState(for: outputPixelFormat)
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

        let sourceSize = CGSize(width: sourceTexture.width, height: sourceTexture.height)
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

        // Pass 1: Compute per-cell luminance, glyph index, foreground color, and underlay.
        guard let computeEncoder = commandBuffer.makeComputeCommandEncoder() else {
            completion?(0)
            throw RendererError.commandBufferFailed
        }
        computeEncoder.setComputePipelineState(cellComputePipeline)
        computeEncoder.setTexture(sourceTexture, index: 0)
        computeEncoder.setTexture(grids.colorGrid, index: 1)
        computeEncoder.setTexture(grids.metaGrid, index: 2)
        computeEncoder.setSamplerState(sourceSampler, index: 0)
        computeEncoder.setBytes(&uniforms, length: MemoryLayout<ASCIIUniforms>.stride, index: 0)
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
        renderEncoder.setFragmentSamplerState(sourceSampler, index: 0)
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

    /// Renders headlessly into a shared-memory `MTLTexture` for automated GPU snapshot tests.
    public func renderOffscreen(
        sourceTexture: MTLTexture,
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
