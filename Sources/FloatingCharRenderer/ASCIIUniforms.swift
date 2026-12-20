import CoreGraphics
import FloatingCharCore
import simd

/// Uniform payload matching `struct ASCIIUniforms` in `ASCIIShader.metal` byte-for-byte (112 bytes).
public struct ASCIIUniforms: Equatable, Sendable {
    public var viewportSize: SIMD2<Float>
    public var cellSize: SIMD2<Float>
    public var uvScale: SIMD2<Float>
    public var glyphInfo: SIMD2<Float>       // x = glyphCount, y = sharpness
    public var tintColor: SIMD4<Float>
    public var backgroundColor: SIMD4<Float>
    public var viewportRegion: SIMD4<Float>  // x = offsetU, y = offsetV, z = scaleU, w = scaleV
    public var brightness: Float
    public var contrast: Float
    public var gamma: Float
    public var saturation: Float
    public var backgroundBleed: Float
    public var colorMode: UInt32
    public var paletteID: UInt32
    public var perPixelColor: UInt32

    public init(
        viewportSize: CGSize,
        cellSize: CGSize,
        uvTransform: UVTransform,
        viewportRegion: ViewportRegion = .full,
        glyphCount: Int,
        config: ASCIIVisualConfig
    ) {
        self.viewportSize = SIMD2(Float(max(1, viewportSize.width)), Float(max(1, viewportSize.height)))
        self.cellSize = SIMD2(Float(max(1, cellSize.width)), Float(max(1, cellSize.height)))
        self.uvScale = SIMD2(Float(uvTransform.scaleX), Float(uvTransform.scaleY))
        self.glyphInfo = SIMD2(Float(max(1, glyphCount)), Float(config.sharpness))
        self.tintColor = SIMD4(Float(config.tintColor.red), Float(config.tintColor.green), Float(config.tintColor.blue), 1)
        self.backgroundColor = SIMD4(Float(config.backgroundColor.red), Float(config.backgroundColor.green), Float(config.backgroundColor.blue), 1)
        self.viewportRegion = SIMD4(
            Float(viewportRegion.offsetU),
            Float(viewportRegion.offsetV),
            Float(viewportRegion.scaleU),
            Float(viewportRegion.scaleV)
        )
        self.brightness = Float(config.brightness)
        self.contrast = Float(config.contrast)
        self.gamma = Float(config.gamma)
        self.saturation = Float(config.saturation)
        self.backgroundBleed = Float(config.backgroundBleed)
        self.colorMode = Self.colorModeCode(config.colorMode)
        self.paletteID = config.palette.code
        self.perPixelColor = config.perPixelColor ? 1 : 0
    }

    public static func colorModeCode(_ mode: ColorMode) -> UInt32 {
        switch mode {
        case .monochrome: 0
        case .tinted: 1
        case .fullColor: 2
        case .inverted: 3
        case .palette: 4
        }
    }
}
