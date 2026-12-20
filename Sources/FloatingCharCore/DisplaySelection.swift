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

/// Persisted display-targeting policy supporting automatic all-screen mirroring
/// and manual per-display selection keyed by stable hardware UUID.
public struct DisplaySelectionConfig: Equatable, Hashable, Codable, Sendable {
    public var mode: DisplaySelectionMode
    public var selectedDisplayUUIDs: Set<String>

    public init(
        mode: DisplaySelectionMode = .automatic,
        selectedDisplayUUIDs: Set<String> = []
    ) {
        self.mode = mode
        self.selectedDisplayUUIDs = selectedDisplayUUIDs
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
