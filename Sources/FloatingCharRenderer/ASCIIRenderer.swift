import CoreGraphics
import FloatingCharCore
import Foundation
import Metal

/// Single-pass Metal ASCII renderer backed by a cached `CoreText` glyph atlas.
/// Reusable across live `MTKView` draw passes and headless offscreen snapshot tests.
public final class ASCIIRenderer {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let atlasBuilder: GlyphAtlasBuilder

    private let pipelineState: MTLRenderPipelineState
    private let samplerState: MTLSamplerState
    private let outputPixelFormat: MTLPixelFormat

    public init(
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        outputPixelFormat: MTLPixelFormat = .bgra8Unorm
    ) throws {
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

        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.vertexFunction = vertexFunc
        pipelineDescriptor.fragmentFunction = fragmentFunc
        pipelineDescriptor.colorAttachments[0].pixelFormat = outputPixelFormat

        do {
            self.pipelineState = try resolvedDevice.makeRenderPipelineState(descriptor: pipelineDescriptor)
        } catch {
            throw RendererError.pipelineCreationFailed("Render pipeline failed: \(error)")
        }

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let sampler = resolvedDevice.makeSamplerState(descriptor: samplerDescriptor) else {
            throw RendererError.pipelineCreationFailed("Failed to create sampler state")
        }

        self.device = resolvedDevice
        self.commandQueue = queue
        self.atlasBuilder = GlyphAtlasBuilder(device: resolvedDevice)
        self.samplerState = sampler
        self.outputPixelFormat = outputPixelFormat
    }

    /// Encodes a single-pass ASCII draw into the provided render pass descriptor and presents `drawable`.
    public func render(
        sourceTexture: MTLTexture,
        renderPassDescriptor: MTLRenderPassDescriptor,
        drawable: MTLDrawable?,
        viewportSize: CGSize,
        config: ASCIIVisualConfig,
        waitUntilCompleted: Bool = false
    ) throws {
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            throw RendererError.commandBufferFailed
        }

        let metrics = ASCIIGridCalculator.gridMetrics(
            viewportSize: viewportSize,
            cellWidth: config.cellWidth
        )
        let atlasKey = GlyphAtlasKey(
            characters: config.ramp.characters,
            cellPixelWidth: Int(metrics.cellWidth.rounded()),
            cellPixelHeight: Int(metrics.cellHeight.rounded()),
            fontName: config.fontName
        )
        let atlas = try atlasBuilder.atlas(for: atlasKey)

        let sourceSize = CGSize(width: sourceTexture.width, height: sourceTexture.height)
        let uvTransform = ASCIIGridCalculator.uvTransform(
            sourceSize: sourceSize,
            viewportSize: metrics.viewportSize,
            mode: config.scalingMode
        )

        var uniforms = ASCIIUniforms(
            viewportSize: metrics.viewportSize,
            cellSize: CGSize(width: metrics.cellWidth, height: metrics.cellHeight),
            uvTransform: uvTransform,
            glyphCount: atlas.glyphCount,
            config: config
        )

        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentTexture(sourceTexture, index: 0)
        encoder.setFragmentTexture(atlas.texture, index: 1)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ASCIIUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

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
        config: ASCIIVisualConfig
    ) throws -> MTLTexture {
        let width = max(1, Int(outputSize.width.rounded()))
        let height = max(1, Int(outputSize.height.rounded()))

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: outputPixelFormat,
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
            config: config,
            waitUntilCompleted: true
        )
        return target
    }
}
