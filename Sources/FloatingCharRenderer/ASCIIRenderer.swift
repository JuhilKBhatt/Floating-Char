import CoreGraphics
import FloatingCharCore
import Foundation
import Metal

/// Single-pass Metal ASCII renderer backed by a high-res mipmapped 2D-array glyph atlas
/// and cached render pipelines for 8-bit, 10-bit Display P3, and 16-bit HDR Extended P3 targets.
public final class ASCIIRenderer {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let atlasBuilder: GlyphAtlasBuilder

    private let vertexFunction: MTLFunction
    private let fragmentFunction: MTLFunction
    private var pipelineCache: [MTLPixelFormat: MTLRenderPipelineState] = [:]
    private let sourceSampler: MTLSamplerState
    private let glyphSampler: MTLSamplerState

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
              let fragmentFunc = library.makeFunction(name: "asciiFragment") else {
            throw RendererError.pipelineCreationFailed("Missing shader entry points")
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

    /// Encodes a single-pass HD ASCII draw using Retina-aware `backingScaleFactor`.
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
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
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

        let atlasKey = GlyphAtlasKey(
            characters: config.ramp.characters,
            fontName: config.fontName
        )
        let atlas = try atlasBuilder.atlas(for: atlasKey)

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

        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(sourceTexture, index: 0)
        encoder.setFragmentTexture(atlas.texture, index: 1)
        encoder.setFragmentSamplerState(sourceSampler, index: 0)
        encoder.setFragmentSamplerState(glyphSampler, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ASCIIUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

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
