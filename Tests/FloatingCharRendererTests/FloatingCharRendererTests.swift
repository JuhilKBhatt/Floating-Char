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

    @Test("ASCIIUniforms stride matches Metal struct layout (112 bytes) and SourceMaskParams is 32 bytes")
    func uniformsLayout() {
        #expect(MemoryLayout<ASCIIUniforms>.stride == 112)
        #expect(MemoryLayout<ASCIIUniforms>.alignment == 16)
        #expect(MemoryLayout<ASCIIRenderer.SourceMaskParams>.stride == 32)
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

    @Test("Span viewportRegion slices left/right displays cleanly and brightness 0.0 stays bright")
    func spanViewportAndBrightnessCalibration() throws {
        let renderer = try ASCIIRenderer()
        let device = renderer.device

        // Build left-half RED / right-half BLUE split texture (32x16).
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 32, height: 16, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let split = try #require(device.makeTexture(descriptor: desc))
        var pixels = [UInt8](repeating: 255, count: 32 * 16 * 4)
        for y in 0..<16 {
            for x in 0..<32 {
                let i = (y * 32 + x) * 4
                pixels[i] = x < 16 ? 255 : 0      // R
                pixels[i + 1] = 20                // G
                pixels[i + 2] = x < 16 ? 0 : 255  // B
                pixels[i + 3] = 255               // A
            }
        }
        split.replace(region: MTLRegionMake2D(0, 0, 32, 16), mipmapLevel: 0, withBytes: pixels, bytesPerRow: 32 * 4)

        let cfg = ASCIIVisualConfig(ramp: .blocks, cellWidth: 8, colorMode: .fullColor, colorDepth: .eightBit, brightness: 0.0, sharpness: 0, backgroundBleed: 0)
        let unionSize = CGSize(width: 240, height: 80)

        let leftOut = try renderer.renderOffscreen(
            sourceTexture: split,
            outputSize: CGSize(width: 120, height: 80),
            viewportRegion: ViewportRegion(offsetU: 0, offsetV: 0, scaleU: 0.5, scaleV: 1.0),
            framingViewportSize: unionSize,
            config: cfg
        )
        let rightOut = try renderer.renderOffscreen(
            sourceTexture: split,
            outputSize: CGSize(width: 120, height: 80),
            viewportRegion: ViewportRegion(offsetU: 0.5, offsetV: 0, scaleU: 0.5, scaleV: 1.0),
            framingViewportSize: unionSize,
            config: cfg
        )
        let leftAvg = averageRGB(readBGRA(leftOut))
        let rightAvg = averageRGB(readBGRA(rightOut))
        #expect(leftAvg.r > leftAvg.b * 2.0)
        #expect(rightAvg.b > rightAvg.r * 2.0)

        // Midtone gray at brightness=0.0 renders bright, while brightness=1.2 renders even brighter.
        let gray = try makeSolidTexture(device: device, width: 16, height: 16, r: 70, g: 70, b: 70)
        let baseAvg = averageRGB(readBGRA(try renderer.renderOffscreen(sourceTexture: gray, outputSize: CGSize(width: 120, height: 80), config: cfg)))
        var brighterCfg = cfg
        brighterCfg.brightness = 1.2
        let boostAvg = averageRGB(readBGRA(try renderer.renderOffscreen(sourceTexture: gray, outputSize: CGSize(width: 120, height: 80), config: brighterCfg)))
        #expect(baseAvg.r > 80)
        #expect(boostAvg.r > baseAvg.r)
    }

    @Test("Subject Only and Background mask modes isolate ASCII glyphs cleanly to the masked half")
    func subjectOnlyAndBackgroundMasking() throws {
        let renderer = try ASCIIRenderer()
        let device = renderer.device

        // Solid orange-ish source so smooth background is clearly distinguishable from monochrome white/black ASCII glyphs.
        let src = try makeSolidTexture(device: device, width: 32, height: 32, r: 220, g: 110, b: 40)

        let maskDesc = MTLTextureDescriptor()
        maskDesc.textureType = .type2DArray
        maskDesc.pixelFormat = .r8Unorm
        maskDesc.width = 32
        maskDesc.height = 1
        maskDesc.arrayLength = 1
        maskDesc.usage = [.shaderRead]
        maskDesc.storageMode = .shared
        let maskTex = try #require(device.makeTexture(descriptor: maskDesc))
        var maskBytes = [UInt8](repeating: 0, count: 32)
        for x in 16..<32 { maskBytes[x] = 255 } // left=0 (background), right=255 (subject)
        maskTex.replace(region: MTLRegionMake2D(0, 0, 32, 1), mipmapLevel: 0, slice: 0, withBytes: maskBytes, bytesPerRow: 32, bytesPerImage: 32)

        func halfVarianceRGB(_ bgra: [UInt8], width: Int, height: Int, rightHalf: Bool) -> Double {
            let xStart = rightHalf ? width / 2 + 8 : 0
            let xEnd = rightHalf ? width : width / 2 - 8
            var sumR = 0.0, sumB = 0.0, n = 0.0
            for y in 0..<height {
                for x in xStart..<xEnd {
                    let o = (y * width + x) * 4
                    sumB += Double(bgra[o])
                    sumR += Double(bgra[o + 2])
                    n += 1
                }
            }
            let meanR = sumR / n
            let meanB = sumB / n
            return abs(meanR - meanB) // Smooth orange source has large R-B delta; monochrome glyphs stay near 0!
        }

        let size = CGSize(width: 160, height: 80)
        var subjCfg = ASCIIVisualConfig(ramp: .standard, cellWidth: 8, colorMode: .monochrome, maskMode: .subjectOnly, colorDepth: .eightBit, sharpness: 0, backgroundBleed: 0)
        let subjOut = readBGRA(try renderer.renderOffscreen(sourceTexture: src, maskTexture: maskTex, maskSliceIndex: 0, outputSize: size, pixelFormat: .bgra8Unorm, config: subjCfg))
        let subjLeftDelta = halfVarianceRGB(subjOut, width: 160, height: 80, rightHalf: false)
        let subjRightDelta = halfVarianceRGB(subjOut, width: 160, height: 80, rightHalf: true)
        #expect(subjLeftDelta > 120) // Pure smooth orange source
        #expect(subjRightDelta < 35) // Monochrome ASCII glyphs (with 16% feathered underlay)

        subjCfg.maskMode = .backgroundOnly
        let bgOut = readBGRA(try renderer.renderOffscreen(sourceTexture: src, maskTexture: maskTex, maskSliceIndex: 0, outputSize: size, pixelFormat: .bgra8Unorm, config: subjCfg))
        let bgLeftDelta = halfVarianceRGB(bgOut, width: 160, height: 80, rightHalf: false)
        let bgRightDelta = halfVarianceRGB(bgOut, width: 160, height: 80, rightHalf: true)
        #expect(bgLeftDelta < 35)    // Monochrome ASCII background (with 16% feathered underlay)
        #expect(bgRightDelta > 120)  // Pure smooth orange subject
    }

    @Test("Per-pixel alpha mask leaves diagonal background untouched and keeps fullColor subject glowing")
    func perPixelDiagonalAlphaMaskAndFullColorBackdrop() throws {
        let renderer = try ASCIIRenderer()
        let device = renderer.device

        // Bright golden/white source mimicking Archangel wings against a bright sky.
        let src = try makeSolidTexture(device: device, width: 64, height: 64, r: 235, g: 190, b: 120)

        let maskDesc = MTLTextureDescriptor()
        maskDesc.textureType = .type2DArray
        maskDesc.pixelFormat = .r8Unorm
        maskDesc.width = 160
        maskDesc.height = 80
        maskDesc.arrayLength = 1
        maskDesc.usage = [.shaderRead]
        maskDesc.storageMode = .shared
        let maskTex = try #require(device.makeTexture(descriptor: maskDesc))
        var maskBytes = [UInt8](repeating: 0, count: 160 * 80)
        // Diagonal boundary inside a large 20px-wide cell so any cell-box bleed is immediately exposed.
        for y in 0..<80 {
            for x in 0..<160 {
                maskBytes[y * 160 + x] = (x > y * 2) ? 255 : 0
            }
        }
        maskTex.replace(
            region: MTLRegionMake2D(0, 0, 160, 80),
            mipmapLevel: 0,
            slice: 0,
            withBytes: maskBytes,
            bytesPerRow: 160,
            bytesPerImage: 160 * 80
        )

        let cfg = ASCIIVisualConfig(
            ramp: .standard,
            cellWidth: 20,
            colorMode: .fullColor,
            maskMode: .subjectOnly,
            subjectBackdrop: 0.84,
            colorDepth: .eightBit,
            sharpness: 0,
            backgroundBleed: 0
        )
        let out = readBGRA(try renderer.renderOffscreen(
            sourceTexture: src,
            maskTexture: maskTex,
            maskSliceIndex: 0,
            outputSize: CGSize(width: 160, height: 80),
            pixelFormat: .bgra8Unorm,
            config: cfg
        ))

        // Pixel at (x=10, y=10) lies in the SAME cell [0,20]x[0,40] as masked pixels (x=18,y=5),
        // yet sits outside the diagonal mask (10 <= 20). Per-pixel masking must leave it pure rawBg!
        let bgOffset = (10 * 160 + 10) * 4
        #expect(abs(Int(out[bgOffset + 2]) - 235) <= 2) // R
        #expect(abs(Int(out[bgOffset + 1]) - 190) <= 2) // G
        #expect(abs(Int(out[bgOffset]) - 120) <= 2)     // B

        // Inside the bright masked region (x=130, y=10), fullColor backdrop must stay warm and glowing (not crushed black).
        var sumR = 0.0, n = 0.0
        for y in 4..<20 {
            for x in 110..<150 {
                let o = (y * 160 + x) * 4
                sumR += Double(out[o + 2])
                n += 1
            }
        }
        #expect(sumR / n > 100.0)
    }

    @Test("ProceduralParams stride is 32 bytes and all built-in presets render & animate cleanly")
    func proceduralPresetsRenderAndAnimate() throws {
        #expect(MemoryLayout<ASCIIRenderer.ProceduralParams>.stride == 32)
        #expect(MemoryLayout<ASCIIUniforms>.stride == 112)
        #expect(MemoryLayout<ASCIIRenderer.SourceMaskParams>.stride == 32)

        let renderer = try ASCIIRenderer()
        let cfg = ASCIIVisualConfig(cellWidth: 8, colorMode: .fullColor, colorDepth: .eightBit)
        let size = CGSize(width: 640, height: 360)

        for preset in BuiltInWallpaperPreset.allCases {
            let tA: Double = (preset == .animeGirl) ? 1.0 : 0.0
            let tB: Double = (preset == .animeGirl) ? 3.65 : 2.0
            let frame0 = readBGRA(try renderer.renderProceduralOffscreen(
                preset: preset,
                time: tA,
                outputSize: size,
                pixelFormat: .bgra8Unorm,
                config: cfg
            ))
            let frame1 = readBGRA(try renderer.renderProceduralOffscreen(
                preset: preset,
                time: tB,
                outputSize: size,
                pixelFormat: .bgra8Unorm,
                config: cfg
            ))

            var litPixels = 0
            var diffPixels = 0
            var pinkPixels = 0
            let totalPixels = 640 * 360
            for i in 0..<totalPixels {
                let o = i * 4
                let b = Int(frame0[o])
                let g = Int(frame0[o + 1])
                let r = Int(frame0[o + 2])
                if r + g + b > 30 {
                    litPixels += 1
                    if r > g + 25 && b > g + 10 {
                        pinkPixels += 1
                    }
                }
                if abs(b - Int(frame1[o])) + abs(g - Int(frame1[o + 1])) + abs(r - Int(frame1[o + 2])) > 12 {
                    diffPixels += 1
                }
            }

            #expect(litPixels > 500, "Preset \(preset.rawValue) rendered too few lit pixels: \(litPixels)")
            #expect(diffPixels > 100, "Preset \(preset.rawValue) did not animate between t=\(tA) and t=\(tB) (diff=\(diffPixels))")
            if preset == .sakuraTree {
                #expect(pinkPixels > 200, "Sakura Tree should feature dominant pink blossom pixels, got \(pinkPixels)")
            }
            // Verify pure #000000 background corner pixels on all 4 curated presets.
            #expect(frame0[0] == 0 && frame0[1] == 0 && frame0[2] == 0,
                    "Preset \(preset.rawValue) top-left background pixel must be pure black")
        }
    }

    @Test("Sakura Tree anchors trunk/ground/sky and animates calmly without full-screen motion churn")
    func sakuraTreeMotionIsCalmAndAnchored() throws {
        let renderer = try ASCIIRenderer()
        let cfg = ASCIIVisualConfig(cellWidth: 7.5, colorMode: .fullColor, colorDepth: .eightBit)
        let w = 1920
        let h = 1080
        let size = CGSize(width: w, height: h)

        // Warm up CoreText glyph atlas before measuring steady-state frame time.
        _ = try renderer.renderProceduralOffscreen(
            preset: .sakuraTree, time: 0.0, outputSize: size, pixelFormat: .bgra8Unorm, config: cfg
        )

        let t0 = CFAbsoluteTimeGetCurrent()
        let frameA = readBGRA(try renderer.renderProceduralOffscreen(
            preset: .sakuraTree, time: 2.0, outputSize: size, pixelFormat: .bgra8Unorm, config: cfg
        ))
        let renderMS = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let frameB = readBGRA(try renderer.renderProceduralOffscreen(
            preset: .sakuraTree, time: 2.5, outputSize: size, pixelFormat: .bgra8Unorm, config: cfg
        ))

        func regionDiffPct(xRange: Range<Int>, yRange: Range<Int>, threshold: Int = 18) -> (pct: Double, count: Int) {
            var changed = 0
            var total = 0
            for y in yRange {
                for x in xRange {
                    let o = (y * w + x) * 4
                    let d = abs(Int(frameA[o]) - Int(frameB[o]))
                          + abs(Int(frameA[o + 1]) - Int(frameB[o + 1]))
                          + abs(Int(frameA[o + 2]) - Int(frameB[o + 2]))
                    if d > threshold { changed += 1 }
                    total += 1
                }
            }
            return (Double(changed) / Double(max(1, total)) * 100.0, changed)
        }

        let totalDiff = regionDiffPct(xRange: 0..<w, yRange: 0..<h)
        let canopyDiff = regionDiffPct(xRange: 400..<1520, yRange: 100..<580)
        let trunkDiff = regionDiffPct(xRange: 860..<1060, yRange: 620..<920)
        let groundDiff = regionDiffPct(xRange: 0..<w, yRange: 930..<1060)
        let outerSkyDiff = regionDiffPct(xRange: 0..<320, yRange: 100..<760)

        print(String(format: "CALM_CHECK 1080p render=%.2fms total=%.2f%% (%d px) canopy=%.2f%% trunk=%.2f%% ground=%.2f%% outerSky=%.2f%%",
                     renderMS, totalDiff.pct, totalDiff.count, canopyDiff.pct, trunkDiff.pct, groundDiff.pct, outerSkyDiff.pct))

        #expect(totalDiff.count > 100, "Sakura Tree should animate gently between t=2.0 and t=2.5")
        #expect(totalDiff.pct < 12.0, "Total screen churn too high: \(totalDiff.pct)%")
        #expect(trunkDiff.pct < 0.5, "Trunk should stay anchored (got \(trunkDiff.pct)%)")
        #expect(groundDiff.pct < 0.5, "Ground bed should stay anchored (got \(groundDiff.pct)%)")
        #expect(outerSkyDiff.pct < 0.5, "Outer night sky should stay anchored (got \(outerSkyDiff.pct)%)")
        #expect(renderMS < 25.0, "1080p offscreen sync render unexpectedly slow: \(renderMS) ms")

        // Verify pure black borders on all 4 corners of every lit cell even with odd cellWidth=9 (straddling 2x2 quads)
        // and backgroundBleed > 0 (ignoring corners immediately adjacent to a glyph descender/stroke like 'y').
        let bleedCfg = ASCIIVisualConfig(cellWidth: 9, colorMode: .fullColor, colorDepth: .eightBit, backgroundBleed: 0.6)
        let bleedBytes = readBGRA(try renderer.renderProceduralOffscreen(
            preset: .sakuraTree, time: 2.0, outputSize: CGSize(width: 640, height: 360), pixelFormat: .bgra8Unorm, config: bleedCfg
        ))
        let cellW = 9
        let cellH = Int(ceil(9.0 * ASCIIGridCalculator.defaultCellAspectRatio))
        var checkedLitCells = 0
        var nonBlackIsolatedCorners = 0
        for row in 6..<18 {
            for col in 16..<48 {
                let x0 = col * cellW
                let y0 = row * cellH
                guard x0 + cellW <= 640, y0 + cellH <= 360 else { continue }
                var hasLit = false
                for y in y0..<(y0 + cellH) {
                    for x in x0..<(x0 + cellW) {
                        let o = (y * 640 + x) * 4
                        if Int(bleedBytes[o]) + Int(bleedBytes[o + 1]) + Int(bleedBytes[o + 2]) > 80 {
                            hasLit = true
                            break
                        }
                    }
                    if hasLit { break }
                }
                if hasLit {
                    checkedLitCells += 1
                    let corners: [(cx: Int, cy: Int, nx: Int, ny: Int)] = [
                        (x0, y0, 1, 1),
                        (x0 + cellW - 1, y0, -1, 1),
                        (x0, y0 + cellH - 1, 1, -1),
                        (x0 + cellW - 1, y0 + cellH - 1, -1, -1)
                    ]
                    for c in corners {
                        let adjH = ((c.cy * 640) + (c.cx + c.nx)) * 4
                        let adjV = (((c.cy + c.ny) * 640) + c.cx) * 4
                        let neighborBright = max(
                            Int(bleedBytes[adjH]) + Int(bleedBytes[adjH + 1]) + Int(bleedBytes[adjH + 2]),
                            Int(bleedBytes[adjV]) + Int(bleedBytes[adjV + 1]) + Int(bleedBytes[adjV + 2])
                        )
                        if neighborBright > 40 { continue } // corner touches an actual glyph stroke/descender
                        let co = (c.cy * 640 + c.cx) * 4
                        if bleedBytes[co] != 0 || bleedBytes[co + 1] != 0 || bleedBytes[co + 2] != 0 {
                            nonBlackIsolatedCorners += 1
                        }
                    }
                }
            }
        }
        #expect(checkedLitCells > 20, "Expected lit canopy cells to inspect, got \(checkedLitCells)")
        #expect(nonBlackIsolatedCorners == 0, "Expected pure black on all isolated cell corners, found \(nonBlackIsolatedCorners) tinted corners across \(checkedLitCells) lit cells")
    }
}
