import CoreGraphics
import CoreText
import FloatingCharCore
import Metal

/// Cache key describing when the pre-baked glyph atlas texture must be rebuilt.
public struct GlyphAtlasKey: Equatable, Hashable, Sendable {
    public let characters: String
    public let cellPixelWidth: Int
    public let cellPixelHeight: Int
    public let fontName: String

    public init(characters: String, cellPixelWidth: Int, cellPixelHeight: Int, fontName: String) {
        self.characters = characters
        self.cellPixelWidth = max(4, cellPixelWidth)
        self.cellPixelHeight = max(8, cellPixelHeight)
        self.fontName = fontName
    }
}

/// Result of building a horizontal-strip `r8Unorm` glyph atlas texture.
public struct GlyphAtlas: @unchecked Sendable {
    public let key: GlyphAtlasKey
    public let texture: MTLTexture
    public let glyphCount: Int
    public let cellPixelWidth: Int
    public let cellPixelHeight: Int
}

public enum RendererError: Error, Equatable, Sendable {
    case metalDeviceUnavailable
    case shaderResourceMissing
    case pipelineCreationFailed(String)
    case textureAllocationFailed
    case commandBufferFailed
}

/// Pre-bakes a monospace character ramp into a reusable `r8Unorm` Metal texture via `CoreText`.
public final class GlyphAtlasBuilder {
    private let device: MTLDevice
    private var cachedAtlas: GlyphAtlas?

    public init(device: MTLDevice) {
        self.device = device
    }

    /// Returns the cached atlas when `key` matches, or rasterizes a new strip texture.
    public func atlas(for key: GlyphAtlasKey) throws -> GlyphAtlas {
        if let cached = cachedAtlas, cached.key == key {
            return cached
        }
        let built = try buildAtlas(for: key)
        cachedAtlas = built
        return built
    }

    /// Clears the cached texture.
    public func invalidateCache() {
        cachedAtlas = nil
    }

    private func buildAtlas(for key: GlyphAtlasKey) throws -> GlyphAtlas {
        let glyphs = Array(key.characters)
        let glyphCount = max(1, glyphs.count)
        let cellW = key.cellPixelWidth
        let cellH = key.cellPixelHeight
        let totalW = cellW * glyphCount
        let totalH = cellH

        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(
            data: nil,
            width: totalW,
            height: totalH,
            bitsPerComponent: 8,
            bytesPerRow: totalW,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            throw RendererError.textureAllocationFailed
        }

        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setAllowsFontSmoothing(false)
        context.setFillColor(gray: 1, alpha: 1)

        // Fit font size neatly inside the cell height.
        let fontSize = CGFloat(cellH) * 0.78
        let font = CTFontCreateWithName(key.fontName as CFString, fontSize, nil)
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let lineHeight = ascent + descent

        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ]

        for (index, ch) in glyphs.enumerated() {
            let attrString = NSAttributedString(string: String(ch), attributes: attributes)
            let line = CTLineCreateWithAttributedString(attrString)
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            let cellOriginX = CGFloat(index * cellW)
            let drawX = cellOriginX + (CGFloat(cellW) - bounds.width) * 0.5 - bounds.origin.x
            let drawY = (CGFloat(cellH) - lineHeight) * 0.5 + descent
            context.textPosition = CGPoint(x: drawX, y: drawY)
            CTLineDraw(line, context)
        }

        guard let rawData = context.data else {
            throw RendererError.textureAllocationFailed
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: totalW,
            height: totalH,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw RendererError.textureAllocationFailed
        }

        texture.replace(
            region: MTLRegionMake2D(0, 0, totalW, totalH),
            mipmapLevel: 0,
            withBytes: rawData,
            bytesPerRow: totalW
        )

        return GlyphAtlas(
            key: key,
            texture: texture,
            glyphCount: glyphCount,
            cellPixelWidth: cellW,
            cellPixelHeight: cellH
        )
    }
}
