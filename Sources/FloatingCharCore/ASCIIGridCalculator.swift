import CoreGraphics
import Foundation

/// Computed ASCII grid dimensions in cells and pixels.
public struct GridMetrics: Equatable, Sendable {
    public let columns: Int
    public let rows: Int
    public let cellWidth: Double
    public let cellHeight: Double
    public let viewportSize: CGSize

    public init(columns: Int, rows: Int, cellWidth: Double, cellHeight: Double, viewportSize: CGSize) {
        self.columns = max(1, columns)
        self.rows = max(1, rows)
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight
        self.viewportSize = viewportSize
    }
}

/// Normalized UV transform mapping viewport UVs [0, 1] into source media UVs.
/// Source UV = (viewportUV - 0.5) * scale + 0.5.
/// Out-of-bounds values (< 0 or > 1) represent letterbox/pillarbox regions in `.fit` mode.
public struct UVTransform: Equatable, Sendable {
    public let scaleX: Double
    public let scaleY: Double

    public init(scaleX: Double, scaleY: Double) {
        self.scaleX = scaleX
        self.scaleY = scaleY
    }

    public func map(viewportU: Double, viewportV: Double) -> (u: Double, v: Double) {
        let u = (viewportU - 0.5) * scaleX + 0.5
        let v = (viewportV - 0.5) * scaleY + 0.5
        return (u, v)
    }

    public func isInsideSource(u: Double, v: Double) -> Bool {
        u >= 0 && u <= 1 && v >= 0 && v <= 1
    }
}

/// Pure, deterministic ASCII grid, aspect-ratio, luminance, and glyph-mapping math.
public enum ASCIIGridCalculator {
    /// Typical height/width aspect ratio for monospace glyphs.
    public static let defaultCellAspectRatio: Double = 2.0

    /// Computes grid columns, rows, and cell dimensions for a viewport.
    public static func gridMetrics(
        viewportSize: CGSize,
        cellWidth: Double,
        cellAspectRatio: Double = defaultCellAspectRatio
    ) -> GridMetrics {
        let safeWidth = max(1.0, Double(viewportSize.width))
        let safeHeight = max(1.0, Double(viewportSize.height))
        let clampedCellW = cellWidth.clamped(to: ASCIIVisualConfig.cellWidthRange)
        let clampedAspect = max(0.5, cellAspectRatio)
        let cellH = clampedCellW * clampedAspect

        let columns = max(1, Int(ceil(safeWidth / clampedCellW)))
        let rows = max(1, Int(ceil(safeHeight / cellH)))
        return GridMetrics(
            columns: columns,
            rows: rows,
            cellWidth: clampedCellW,
            cellHeight: cellH,
            viewportSize: CGSize(width: safeWidth, height: safeHeight)
        )
    }

    /// Computes UV scaling factors for `.fit` (letterbox/pillarbox) or `.fill` (crop) framing.
    public static func uvTransform(
        sourceSize: CGSize,
        viewportSize: CGSize,
        mode: ScalingMode
    ) -> UVTransform {
        guard sourceSize.width > 0, sourceSize.height > 0,
              viewportSize.width > 0, viewportSize.height > 0 else {
            return UVTransform(scaleX: 1, scaleY: 1)
        }

        let sourceAspect = Double(sourceSize.width / sourceSize.height)
        let viewportAspect = Double(viewportSize.width / viewportSize.height)

        switch mode {
        case .fit:
            if viewportAspect > sourceAspect {
                // Viewport is wider than source -> pillarbox left/right
                return UVTransform(scaleX: viewportAspect / sourceAspect, scaleY: 1.0)
            } else {
                // Viewport is taller than source -> letterbox top/bottom
                return UVTransform(scaleX: 1.0, scaleY: sourceAspect / viewportAspect)
            }
        case .fill:
            if viewportAspect > sourceAspect {
                // Viewport is wider than source -> crop top/bottom
                return UVTransform(scaleX: 1.0, scaleY: sourceAspect / viewportAspect)
            } else {
                // Viewport is taller than source -> crop left/right
                return UVTransform(scaleX: viewportAspect / sourceAspect, scaleY: 1.0)
            }
        }
    }

    /// Rec. 709 relative luminance calculation matching the Metal shader.
    public static func rec709Luminance(red: Double, green: Double, blue: Double) -> Double {
        let luma = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        return luma.clamped(to: 0...1)
    }

    /// Applies contrast, brightness, gamma, and optional inversion matching the Metal shader.
    public static func adjustLuminance(
        _ luminance: Double,
        brightness: Double = 0,
        contrast: Double = 1.0,
        gamma: Double = 1.0,
        inverted: Bool = false
    ) -> Double {
        var value = luminance.clamped(to: 0...1)
        value = (value - 0.5) * contrast + 0.5 + brightness
        value = value.clamped(to: 0...1)
        if gamma > 0 {
            value = pow(value, 1.0 / gamma)
        }
        value = value.clamped(to: 0...1)
        return inverted ? (1.0 - value) : value
    }

    /// Maps normalized luminance [0, 1] to a valid glyph index in [0, rampCount - 1].
    public static func glyphIndex(forLuminance luminance: Double, rampCount: Int) -> Int {
        guard rampCount > 1 else { return 0 }
        let clamped = luminance.clamped(to: 0...1)
        let scaled = clamped * Double(rampCount - 1)
        return Int(scaled.rounded(.toNearestOrAwayFromZero)).clamped(to: 0...(rampCount - 1))
    }
}
