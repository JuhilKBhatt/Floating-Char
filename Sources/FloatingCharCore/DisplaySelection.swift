import CoreGraphics
import Foundation

/// Controls whether live ASCII wallpapers target all connected displays automatically
/// or only user-selected displays.
public enum DisplaySelectionMode: String, CaseIterable, Equatable, Hashable, Codable, Sendable {
    case automatic
    case manual

    public var displayName: String {
        switch self {
        case .automatic: "Automatic"
        case .manual: "Manual"
        }
    }
}

/// Controls how wallpapers are mapped across multiple enabled displays.
public enum MultiDisplayWallpaperMode: String, CaseIterable, Equatable, Hashable, Codable, Sendable {
    case mirror
    case span
    case separate

    public var displayName: String {
        switch self {
        case .mirror: "Mirror"
        case .span: "Span"
        case .separate: "Per Display"
        }
    }

    public var descriptionText: String {
        switch self {
        case .mirror:
            "Shows the same wallpaper full-frame on every enabled display."
        case .span:
            "Overlaps one continuous wallpaper seamlessly across the physical display layout."
        case .separate:
            "Assign an independent photo, GIF, or video to each display."
        }
    }
}

/// Normalized top-left-origin UV sub-rectangle mapped onto a single display viewport.
/// Used in `.span` mode so each monitor renders its exact slice of the combined canvas.
public struct ViewportRegion: Equatable, Hashable, Sendable {
    public let offsetU: Double
    public let offsetV: Double
    public let scaleU: Double
    public let scaleV: Double

    public static let full = ViewportRegion(offsetU: 0, offsetV: 0, scaleU: 1, scaleV: 1)

    public init(offsetU: Double, offsetV: Double, scaleU: Double, scaleV: Double) {
        self.offsetU = offsetU
        self.offsetV = offsetV
        self.scaleU = max(0.0001, scaleU)
        self.scaleV = max(0.0001, scaleV)
    }
}

/// Pure geometry math for spanning one continuous wallpaper across multiple displays.
public enum DisplaySpanLayout {
    /// Computes the bounding rectangle covering all supplied displays (AppKit coordinates).
    public static func unionFrame(of displays: [DisplayDescriptor]) -> CGRect {
        guard let first = displays.first else { return .zero }
        return displays.dropFirst().reduce(first.frame) { $0.union($1.frame) }
    }

    /// Computes the top-left-origin UV sub-region of `displayFrame` inside `unionFrame`.
    public static func viewportRegion(for displayFrame: CGRect, in unionFrame: CGRect) -> ViewportRegion {
        guard unionFrame.width > 0, unionFrame.height > 0,
              displayFrame.width > 0, displayFrame.height > 0 else {
            return .full
        }
        let offsetU = Double((displayFrame.minX - unionFrame.minX) / unionFrame.width)
        // Convert AppKit bottom-left Y coordinates to Metal top-left V coordinates.
        let offsetV = Double((unionFrame.maxY - displayFrame.maxY) / unionFrame.height)
        let scaleU = Double(displayFrame.width / unionFrame.width)
        let scaleV = Double(displayFrame.height / unionFrame.height)
        return ViewportRegion(offsetU: offsetU, offsetV: offsetV, scaleU: scaleU, scaleV: scaleV)
    }
}

/// Stable hardware-keyed descriptor representing a connected macOS display.
public struct DisplayDescriptor: Equatable, Hashable, Identifiable, Sendable {
    public let displayID: UInt32
    public let uuid: String
    public let name: String
    public let frame: CGRect
    public let backingScaleFactor: CGFloat
    public let isMain: Bool

    public var id: String { uuid }

    public var pixelWidth: Int {
        Int((frame.width * max(1.0, backingScaleFactor)).rounded())
    }

    public var pixelHeight: Int {
        Int((frame.height * max(1.0, backingScaleFactor)).rounded())
    }

    public var resolutionText: String {
        let scaleLabel = backingScaleFactor >= 1.5 ? " · \(Int(backingScaleFactor.rounded()))×" : ""
        return "\(pixelWidth)×\(pixelHeight)\(scaleLabel)"
    }

    public init(
        displayID: UInt32,
        uuid: String,
        name: String,
        frame: CGRect,
        backingScaleFactor: CGFloat = 1.0,
        isMain: Bool = false
    ) {
        self.displayID = displayID
        self.uuid = uuid
        self.name = name
        self.frame = frame
        self.backingScaleFactor = max(1.0, backingScaleFactor)
        self.isMain = isMain
    }
}

/// Persisted display-targeting policy supporting automatic all-screen mirroring,
/// manual per-display ON/OFF selection, and Mirror / Span / Per-Display wallpaper modes.
public struct DisplaySelectionConfig: Equatable, Hashable, Codable, Sendable {
    public var mode: DisplaySelectionMode
    public var wallpaperMode: MultiDisplayWallpaperMode
    public var selectedDisplayUUIDs: Set<String>

    public init(
        mode: DisplaySelectionMode = .automatic,
        wallpaperMode: MultiDisplayWallpaperMode = .mirror,
        selectedDisplayUUIDs: Set<String> = []
    ) {
        self.mode = mode
        self.wallpaperMode = wallpaperMode
        self.selectedDisplayUUIDs = selectedDisplayUUIDs
    }

    public init(from decoder: Decoder) throws {
        let d = DisplaySelectionConfig()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: try container.decodeIfPresent(DisplaySelectionMode.self, forKey: .mode) ?? d.mode,
            wallpaperMode: try container.decodeIfPresent(MultiDisplayWallpaperMode.self, forKey: .wallpaperMode) ?? d.wallpaperMode,
            selectedDisplayUUIDs: try container.decodeIfPresent(Set<String>.self, forKey: .selectedDisplayUUIDs) ?? d.selectedDisplayUUIDs
        )
    }

    /// Returns the subset of `connected` displays that should host live ASCII windows.
    public func enabledDisplays(from connected: [DisplayDescriptor]) -> [DisplayDescriptor] {
        switch mode {
        case .automatic:
            connected
        case .manual:
            connected.filter { selectedDisplayUUIDs.contains($0.uuid) }
        }
    }

    /// Returns `true` if `uuid` is active under the current selection mode.
    public func isDisplayEnabled(_ uuid: String) -> Bool {
        switch mode {
        case .automatic:
            true
        case .manual:
            selectedDisplayUUIDs.contains(uuid)
        }
    }

    /// Switches between `.automatic` and `.manual`.
    /// When switching to `.manual` with an empty selection, seeds with all currently
    /// connected UUIDs so screens do not abruptly go blank.
    public mutating func setMode(_ newMode: DisplaySelectionMode, connected: [DisplayDescriptor]) {
        if newMode == .manual && selectedDisplayUUIDs.isEmpty {
            selectedDisplayUUIDs = Set(connected.map(\.uuid))
        }
        mode = newMode
    }

    /// Toggles a single display's enabled state.
    /// If currently `.automatic`, transitions to `.manual` with all connected displays except `uuid`.
    public mutating func toggleDisplay(_ uuid: String, connected: [DisplayDescriptor]) {
        if mode == .automatic {
            var enabled = Set(connected.map(\.uuid))
            enabled.remove(uuid)
            selectedDisplayUUIDs = enabled
            mode = .manual
        } else if selectedDisplayUUIDs.contains(uuid) {
            selectedDisplayUUIDs.remove(uuid)
        } else {
            selectedDisplayUUIDs.insert(uuid)
        }
    }

    /// Selects every connected display and keeps `.manual` mode if already manual.
    public mutating func selectAll(connected: [DisplayDescriptor]) {
        selectedDisplayUUIDs = Set(connected.map(\.uuid))
    }

    /// Limits manual selection strictly to the main display (or first connected if none marked main).
    public mutating func selectOnlyMain(connected: [DisplayDescriptor]) {
        mode = .manual
        if let main = connected.first(where: \.isMain) ?? connected.first {
            selectedDisplayUUIDs = [main.uuid]
        } else {
            selectedDisplayUUIDs = []
        }
    }
}
