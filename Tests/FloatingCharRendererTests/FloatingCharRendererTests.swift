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

    @Test("ASCIIUniforms stride matches Metal struct layout (80 bytes)")
    func uniformsLayout() {
        #expect(MemoryLayout<ASCIIUniforms>.stride == 80)
        #expect(MemoryLayout<ASCIIUniforms>.alignment == 16)
    }

    @Test("GlyphAtlasBuilder caches identical keys and rasterizes dense vs space glyphs")
    func glyphAtlasGenerationAndCaching() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let builder = GlyphAtlasBuilder(device: device)
        let key = GlyphAtlasKey(characters: " @", cellPixelWidth: 12, cellPixelHeight: 24, fontName: "Menlo-Regular")

        let first = try builder.atlas(for: key)
        let second = try builder.atlas(for: key)
        #expect(first.texture === second.texture)
        #expect(first.glyphCount == 2)
        #expect(first.texture.width == 24)
        #expect(first.texture.height == 24)

        var bytes = [UInt8](repeating: 0, count: first.texture.width * first.texture.height)
        first.texture.getBytes(
            &bytes,
            bytesPerRow: first.texture.width,
            from: MTLRegionMake2D(0, 0, first.texture.width, first.texture.height),
            mipmapLevel: 0
        )

        var spaceSum = 0
        var atSum = 0
        for y in 0..<24 {
            for x in 0..<12 {
                spaceSum += Int(bytes[y * 24 + x])
                atSum += Int(bytes[y * 24 + (12 + x)])
            }
        }
        #expect(spaceSum == 0)
        #expect(atSum > 1000)
    }

    @Test("ASCIIRenderer offscreen output reflects brightness, inversion, full color, and fit letterboxing")
    func offscreenRenderingModes() throws {
        let renderer = try ASCIIRenderer()
        let black = try makeSolidTexture(device: renderer.device, width: 16, height: 16, r: 0, g: 0, b: 0)
        let white = try makeSolidTexture(device: renderer.device, width: 16, height: 16, r: 255, g: 255, b: 255)
        let red = try makeSolidTexture(device: renderer.device, width: 16, height: 16, r: 255, g: 30, b: 20)
        let outputSize = CGSize(width: 120, height: 80)

        let monoConfig = ASCIIVisualConfig(ramp: .blocks, cellWidth: 10, colorMode: .monochrome, scalingMode: .fill, brightness: 0, contrast: 1.0, gamma: 1.0)
        let blackAvg = averageRGB(readBGRA(try renderer.renderOffscreen(sourceTexture: black, outputSize: outputSize, config: monoConfig)))
        let whiteAvg = averageRGB(readBGRA(try renderer.renderOffscreen(sourceTexture: white, outputSize: outputSize, config: monoConfig)))
        #expect(whiteAvg.r > blackAvg.r + 100)

        // Inverted mode flips luminance: black input renders brighter than white input.
        var invertConfig = monoConfig
        invertConfig.colorMode = .inverted
        invertConfig.tintColor = .white
        let invBlackAvg = averageRGB(readBGRA(try renderer.renderOffscreen(sourceTexture: black, outputSize: outputSize, config: invertConfig)))
        let invWhiteAvg = averageRGB(readBGRA(try renderer.renderOffscreen(sourceTexture: white, outputSize: outputSize, config: invertConfig)))
        #expect(invBlackAvg.r > invWhiteAvg.r + 100)

        // Full color preserves red dominance over green/blue.
        var colorConfig = monoConfig
        colorConfig.colorMode = .fullColor
        let redAvg = averageRGB(readBGRA(try renderer.renderOffscreen(sourceTexture: red, outputSize: outputSize, config: colorConfig)))
        #expect(redAvg.r > redAvg.g * 2.0)
        #expect(redAvg.r > redAvg.b * 2.0)

        // Fit mode pillarboxes a 1:1 white texture inside a 2:1 viewport using backgroundColor.
        var fitConfig = monoConfig
        fitConfig.scalingMode = .fit
        fitConfig.backgroundColor = RGBColor(red: 0, green: 0, blue: 0)
        let fitOut = try renderer.renderOffscreen(sourceTexture: white, outputSize: CGSize(width: 200, height: 100), config: fitConfig)
        let fitBytes = readBGRA(fitOut)
        // Pixel at (x=2, y=50) should be pure background black (0, 0, 0).
        let edgeOffset = (50 * 200 + 2) * 4
        #expect(fitBytes[edgeOffset] == 0)
        #expect(fitBytes[edgeOffset + 1] == 0)
        #expect(fitBytes[edgeOffset + 2] == 0)
    }
}
