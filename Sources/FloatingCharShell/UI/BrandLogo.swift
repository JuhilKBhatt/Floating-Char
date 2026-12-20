import AppKit
import SwiftUI

/// Custom vector brand logo and macOS template menu bar icon for Floating-Char
/// (replaces the generic `"Abc"` SF Symbol).
public enum BrandLogo {
    /// Crisp `18×18pt` monochrome template icon for the macOS menu bar:
    /// a rounded display frame containing floating ASCII matrix sparks.
    public static var menuBarIcon: NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)

            // Outer rounded display frame
            let frameRect = rect.insetBy(dx: 1.5, dy: 2.5)
            let framePath = NSBezierPath(roundedRect: frameRect, xRadius: 3.2, yRadius: 3.2)
            framePath.lineWidth = 1.4
            NSColor.black.setStroke()
            framePath.stroke()

            // Floating geometric ASCII glyph dots/bars inside the frame
            NSColor.black.setFill()
            let drawBar = { (x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) in
                NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: 0.65, yRadius: 0.65).fill()
            }

            // Left floating '#' motif (vertical + horizontal strokes)
            drawBar(4.5, 6.2, 1.25, 5.6)
            drawBar(7.0, 6.2, 1.25, 5.6)
            drawBar(3.6, 9.6, 5.5, 1.15)
            drawBar(3.6, 7.2, 5.5, 1.15)

            // Right floating sparkles (rising ASCII characters)
            drawBar(10.6, 9.7, 3.6, 1.25)
            drawBar(11.8, 8.5, 1.25, 3.6)
            NSBezierPath(ovalIn: NSRect(x: 11.1, y: 5.5, width: 2.1, height: 2.1)).fill()

            return true
        }
        image.isTemplate = true
        return image
    }

    /// High-resolution squircle app icon set on `NSApp.applicationIconImage`.
    public static func appIconImage(size: CGFloat = 256) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let inset = size * 0.08
            let squircleRect = rect.insetBy(dx: inset, dy: inset)
            let radius = size * 0.21
            let path = NSBezierPath(roundedRect: squircleRect, xRadius: radius, yRadius: radius)

            ctx.saveGState()
            path.addClip()

            let bgColors = [
                NSColor(calibratedRed: 0.05, green: 0.06, blue: 0.16, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.12, green: 0.08, blue: 0.28, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.04, green: 0.22, blue: 0.34, alpha: 1.0).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: bgColors, locations: [0.0, 0.55, 1.0]) {
                ctx.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: squircleRect.minX, y: squircleRect.maxY),
                    end: CGPoint(x: squircleRect.maxX, y: squircleRect.minY),
                    options: []
                )
            }

            // Subtle glowing glyphs inside the icon
            let glyphs: [(String, CGFloat, CGFloat, CGFloat, NSColor)] = [
                ("#", 0.20, 0.34, 0.42, NSColor(calibratedRed: 0.16, green: 0.92, blue: 1.0, alpha: 0.95)),
                ("*", 0.58, 0.52, 0.30, NSColor(calibratedRed: 1.0, green: 0.28, blue: 0.72, alpha: 0.95)),
                ("+", 0.60, 0.24, 0.24, NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.28, alpha: 0.92)),
                (".", 0.30, 0.72, 0.22, NSColor(calibratedRed: 0.55, green: 0.96, blue: 0.85, alpha: 0.85))
            ]
            for (ch, rx, ry, rSize, color) in glyphs {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedSystemFont(ofSize: size * rSize, weight: .bold),
                    .foregroundColor: color
                ]
                (ch as NSString).draw(at: NSPoint(x: size * rx, y: size * ry), withAttributes: attrs)
            }

            ctx.restoreGState()

            path.lineWidth = max(1.0, size * 0.015)
            NSColor.white.withAlphaComponent(0.22).setStroke()
            path.stroke()
            return true
        }
        return image
    }
}

/// Crisp SwiftUI squircle brand emblem used in the popover header and Settings → About.
public struct FloatingCharLogoView: View {
    public var size: CGFloat

    public init(size: CGFloat = 34) {
        self.size = size
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.06, green: 0.07, blue: 0.19),
                            Color(red: 0.15, green: 0.09, blue: 0.32),
                            Color(red: 0.04, green: 0.28, blue: 0.42)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                )

            HStack(spacing: size * 0.02) {
                Text("#")
                    .font(.system(size: size * 0.44, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.16, green: 0.92, blue: 1.0))
                VStack(spacing: -size * 0.08) {
                    Text("*")
                        .font(.system(size: size * 0.30, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color(red: 1.0, green: 0.28, blue: 0.72))
                    Text("+")
                        .font(.system(size: size * 0.24, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color(red: 1.0, green: 0.80, blue: 0.28))
                }
            }
        }
        .frame(width: size, height: size)
        .shadow(color: Color.black.opacity(0.22), radius: size * 0.09, y: size * 0.04)
    }
}
