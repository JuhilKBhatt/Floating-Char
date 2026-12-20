import CoreGraphics
import CoreText
import FloatingCharCore
import Foundation
import Metal

/// Cache key decoupled from cell size so dragging Cell Size never rebuilds the glyph atlas.
public struct GlyphAtlasKey: Equatable, Hashable, Sendable {
    public let characters: String
    public let fontName: String

    public init(characters: String, fontName: String) {
        self.characters = characters.isEmpty ? CharacterRamp.standardCharacters : characters
        self.fontName = fontName.isEmpty ? "Menlo-Regular" : fontName
    }
}

/// Mipmapped 2D-array glyph atlas (`64x128` per slice) eliminating neighbor bleeding.
public struct GlyphAtlas: @unchecked Sendable {
    public let key: GlyphAtlasKey
    public let texture: MTLTexture
    public let glyphCount: Int
    public let sliceWidth: Int
    public let sliceHeight: Int
}

public enum RendererError: Error, Equatable, LocalizedError, Sendable {
    case metalDeviceUnavailable
    case shaderResourceMissing
    case pipelineCreationFailed(String)
    case textureAllocationFailed
    case commandBufferFailed

    public var errorDescription: String? {
        switch self {
        case .metalDeviceUnavailable: "Metal GPU device is unavailable."
        case .shaderResourceMissing: "ASCII Metal shader resource is missing."
        case .pipelineCreationFailed(let detail): "Metal pipeline failed: \(detail)"
        case .textureAllocationFailed: "Failed to allocate Metal texture."
        case .commandBufferFailed: "Metal command buffer execution failed."
        }
    }
}

/// Pre-bakes a high-resolution (`64x128`) mipmapped `type2DArray` glyph atlas via `CoreText`.
/// Maintains a small LRU cache so switching fonts or ramps is instant.
public final class GlyphAtlasBuilder: @unchecked Sendable {
    public static let sliceWidth = 64
    public static let sliceHeight = 128
    public static let mipmapLevelCount = 7
    private static let maxCachedEntries = 8

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let lock = NSLock()
    private var cache: [GlyphAtlasKey: GlyphAtlas] = [:]
    private var lruOrder: [GlyphAtlasKey] = []

    public init(device: MTLDevice, commandQueue: MTLCommandQueue? = nil) {
        self.device = device
        self.commandQueue = commandQueue ?? device.makeCommandQueue()!
    }

    public func atlas(for key: GlyphAtlasKey) throws -> GlyphAtlas {
        lock.lock()
        if let existing = cache[key] {
            if let idx = lruOrder.firstIndex(of: key) {
                lruOrder.remove(at: idx)
            }
            lruOrder.append(key)
            lock.unlock()
            return existing
        }
        lock.unlock()

        let built = try buildAtlas(for: key)

        lock.lock()
        cache[key] = built
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(key)
        while lruOrder.count > Self.maxCachedEntries {
            let evicted = lruOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        lock.unlock()

        return built
    }

    public func invalidateCache() {
        lock.lock()
        cache.removeAll()
        lruOrder.removeAll()
        lock.unlock()
    }

    private func buildAtlas(for key: GlyphAtlasKey) throws -> GlyphAtlas {
        let glyphs = Array(key.characters)
        let glyphCount = max(1, glyphs.count)
        let cellW = Self.sliceWidth
        let cellH = Self.sliceHeight
        let bytesPerImage = cellW * cellH

        let desc = MTLTextureDescriptor()
        desc.textureType = .type2DArray
        desc.pixelFormat = .r8Unorm
        desc.width = cellW
        desc.height = cellH
        desc.arrayLength = glyphCount
        desc.mipmapLevelCount = Self.mipmapLevelCount
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: desc) else {
            throw RendererError.textureAllocationFailed
        }

        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(
            data: nil,
            width: cellW,
            height: cellH,
            bitsPerComponent: 8,
            bytesPerRow: cellW,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let rawData = context.data else {
            throw RendererError.textureAllocationFailed
        }

        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setAllowsFontSmoothing(false)

        let fontSize = CGFloat(cellH) * 0.88
        let font = CTFontCreateWithName(key.fontName as CFString, fontSize, nil)
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let lineHeight = ascent + descent

        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ]

        let fullRect = CGRect(x: 0, y: 0, width: cellW, height: cellH)
        for (index, ch) in glyphs.enumerated() {
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(fullRect)
            context.setFillColor(gray: 1, alpha: 1)

            let attrString = NSAttributedString(string: String(ch), attributes: attributes)
            let line = CTLineCreateWithAttributedString(attrString)
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            let drawX = (CGFloat(cellW) - bounds.width) * 0.5 - bounds.origin.x
            let drawY = (CGFloat(cellH) - lineHeight) * 0.5 + descent
            context.textPosition = CGPoint(x: drawX, y: drawY)
            CTLineDraw(line, context)

            texture.replace(
                region: MTLRegionMake2D(0, 0, cellW, cellH),
                mipmapLevel: 0,
                slice: index,
                withBytes: rawData,
                bytesPerRow: cellW,
                bytesPerImage: bytesPerImage
            )
        }

        // Generate GPU mipmaps once so downscaled HD cells stay razor-sharp without aliasing.
        if let commandBuffer = commandQueue.makeCommandBuffer(),
           let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        }

        return GlyphAtlas(
            key: key,
            texture: texture,
            glyphCount: glyphCount,
            sliceWidth: cellW,
            sliceHeight: cellH
        )
    }
}
