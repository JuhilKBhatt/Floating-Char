import CoreGraphics
import FloatingCharCore
import Metal
import Testing
@testable import FloatingCharRenderer

@Suite("FloatingCharRenderer Tests")
struct FloatingCharRendererTests {
    private func makeSolidTexture(device: MTLDevice, width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: desc))
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = r
            pixels[i + 1] = g
            pixels[i + 2] = b
            pixels[i + 3] = 255
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: width * 4
        )
        return texture
    }

    private func readBGRA(_ texture: MTLTexture) -> [UInt8] {
        let count = texture.width * texture.height * 4
        var buffer = [UInt8](repeating: 0, count: count)
        texture.getBytes(
            &buffer,
            bytesPerRow: texture.width * 4,
            from: MTLRegionMake2D(0, 0, texture.width, texture.height),
            mipmapLevel: 0
        )
        return buffer
    }

    private func averageRGB(_ bgra: [UInt8]) -> (r: Double, g: Double, b: Double) {
        let pixelCount = Double(bgra.count / 4)
        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        for i in stride(from: 0, to: bgra.count, by: 4) {
            sumB += Double(bgra[i])
            sumG += Double(bgra[i + 1])
            sumR += Double(bgra[i + 2])
        }
        return (sumR / pixelCount, sumG / pixelCount, sumB / pixelCount)
    }

    private func averageBGR10A2(_ texture: MTLTexture) -> (r: Double, g: Double, b: Double) {
        let count = texture.width * texture.height
        var words = [UInt32](repeating: 0, count: count)
        texture.getBytes(
            &words,
            bytesPerRow: texture.width * 4,
            from: MTLRegionMake2D(0, 0, texture.width, texture.height),
            mipmapLevel: 0
        )
        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        for w in words {
            // bgr10a2Unorm packs B in bits 0..9, G in 10..19, R in 20..29
            sumB += Double(w & 0x3FF) / 1023.0
            sumG += Double((w >> 10) & 0x3FF) / 1023.0
            sumR += Double((w >> 20) & 0x3FF) / 1023.0
        }
        let n = Double(count)
        return (sumR / n, sumG / n, sumB / n)
    }

    @Test("ASCIIUniforms stride matches Metal struct layout (96 bytes)")
    func uniformsLayout() {
        #expect(MemoryLayout<ASCIIUniforms>.stride == 96)
        #expect(MemoryLayout<ASCIIUniforms>.alignment == 16)
    }

    @Test("GlyphAtlasBuilder builds mipmapped 64x128 2D-array atlas and caches across cell sizes")
    func glyphAtlas2DArrayAndCaching() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let builder = GlyphAtlasBuilder(device: device)
        let key = GlyphAtlasKey(characters: " @", fontName: "Menlo-Regular")

        let first = try builder.atlas(for: key)
        let second = try builder.atlas(for: key)
        #expect(first.texture === second.texture)
        #expect(first.texture.textureType == .type2DArray)
        #expect(first.texture.width == GlyphAtlasBuilder.sliceWidth)
        #expect(first.texture.height == GlyphAtlasBuilder.sliceHeight)
        #expect(first.texture.arrayLength == 2)
        #expect(first.texture.mipmapLevelCount == GlyphAtlasBuilder.mipmapLevelCount)

        let w = first.texture.width
        let h = first.texture.height
        var spaceBytes = [UInt8](repeating: 0, count: w * h)
        var atBytes = [UInt8](repeating: 0, count: w * h)
        first.texture.getBytes(&spaceBytes, bytesPerRow: w, bytesPerImage: w * h, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, slice: 0)
        first.texture.getBytes(&atBytes, bytesPerRow: w, bytesPerImage: w * h, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, slice: 1)

        #expect(spaceBytes.reduce(0) { $0 + Int($1) } == 0)
        #expect(atBytes.reduce(0) { $0 + Int($1) } > 50_000)

        // Ensure cell size changes never rebuild the cached atlas in ASCIIRenderer.
        let renderer = try ASCIIRenderer(device: device)
        let solid = try makeSolidTexture(device: device, width: 16, height: 16, r: 200, g: 200, b: 200)
        let a1 = try renderer.atlasBuilder.atlas(for: GlyphAtlasKey(characters: CharacterRamp.standardCharacters, fontName: "Menlo-Regular"))
        _ = try renderer.renderOffscreen(sourceTexture: solid, outputSize: CGSize(width: 64, height: 64), config: ASCIIVisualConfig(ramp: .standard, cellWidth: 6))
        _ = try renderer.renderOffscreen(sourceTexture: solid, outputSize: CGSize(width: 64, height: 64), config: ASCIIVisualConfig(ramp: .standard, cellWidth: 20))
        let a2 = try renderer.atlasBuilder.atlas(for: GlyphAtlasKey(characters: CharacterRamp.standardCharacters, fontName: "Menlo-Regular"))
        #expect(a1.texture === a2.texture)
    }

    @Test("ASCIIRenderer supports 10-bit bgr10a2Unorm, 16-bit rgba16Float, palette, and 8-bit modes")
    func deepColorAndModes() throws {
        let renderer = try ASCIIRenderer()
        let black = try makeSolidTexture(device: renderer.device, width: 16, height: 16, r: 0, g: 0, b: 0)
        let white = try makeSolidTexture(device: renderer.device, width: 16, height: 16, r: 255, g: 255, b: 255)
        let red = try makeSolidTexture(device: renderer.device, width: 16, height: 16, r: 255, g: 30, b: 20)
        let outputSize = CGSize(width: 120, height: 80)

        // 10-bit Display P3 target (default)
        let tenBitConfig = ASCIIVisualConfig(ramp: .blocks, cellWidth: 10, colorMode: .fullColor, colorDepth: .tenBit, backgroundBleed: 0)
        let tenBitOut = try renderer.renderOffscreen(sourceTexture: red, outputSize: outputSize, backingScaleFactor: 2.0, config: tenBitConfig)
        #expect(tenBitOut.pixelFormat == .bgr10a2Unorm)
        let tenBitAvg = averageBGR10A2(tenBitOut)
        #expect(tenBitAvg.r > tenBitAvg.g * 2.0)
        #expect(tenBitAvg.r > tenBitAvg.b * 2.0)

        // 16-bit HDR target
        let hdrConfig = ASCIIVisualConfig(ramp: .blocks, cellWidth: 10, colorMode: .palette, colorDepth: .sixteenBitHDR, palette: .cyberpunk, backgroundBleed: 0)
        let hdrOut = try renderer.renderOffscreen(sourceTexture: white, outputSize: outputSize, backingScaleFactor: 1.0, config: hdrConfig)
        #expect(hdrOut.pixelFormat == .rgba16Float)

        // 8-bit brightness, inversion, and fit letterboxing checks
        let monoConfig = ASCIIVisualConfig(ramp: .blocks, cellWidth: 10, colorMode: .monochrome, colorDepth: .eightBit, scalingMode: .fill, brightness: 0, contrast: 1.0, gamma: 1.0, sharpness: 0, backgroundBleed: 0)
        let blackAvg = averageRGB(readBGRA(try renderer.renderOffscreen(sourceTexture: black, outputSize: outputSize, config: monoConfig)))
        let whiteAvg = averageRGB(readBGRA(try renderer.renderOffscreen(sourceTexture: white, outputSize: outputSize, config: monoConfig)))
        #expect(whiteAvg.r > blackAvg.r + 100)

        var invertConfig = monoConfig
        invertConfig.colorMode = .inverted
        invertConfig.tintColor = .white
        let invBlackAvg = averageRGB(readBGRA(try renderer.renderOffscreen(sourceTexture: black, outputSize: outputSize, config: invertConfig)))
        let invWhiteAvg = averageRGB(readBGRA(try renderer.renderOffscreen(sourceTexture: white, outputSize: outputSize, config: invertConfig)))
        #expect(invBlackAvg.r > invWhiteAvg.r + 100)

        var fitConfig = monoConfig
        fitConfig.scalingMode = .fit
        fitConfig.backgroundColor = .black
        let fitOut = try renderer.renderOffscreen(sourceTexture: white, outputSize: CGSize(width: 200, height: 100), config: fitConfig)
        let fitBytes = readBGRA(fitOut)
        let edgeOffset = (50 * 200 + 2) * 4
        #expect(fitBytes[edgeOffset] == 0)
        #expect(fitBytes[edgeOffset + 1] == 0)
        #expect(fitBytes[edgeOffset + 2] == 0)
    }
}
