import AppKit
import CoreGraphics

/// Pure descriptor capturing the desktop wallpaper window configuration for a display.
public struct ScreenWindowSpec: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let frame: CGRect
    public let backingScaleFactor: CGFloat
    public let windowLevel: Int
    public let ignoresMouseEvents: Bool
    public let collectionBehaviorRawValue: UInt

    /// One layer above `.desktopWindow` so the live layer sits cleanly above macOS `WallpaperAgent`
    /// while remaining strictly below `.desktopIconWindow` (Finder icons).
    public static var desktopWindowLevel: Int {
        Int(CGWindowLevelForKey(.desktopWindow)) + 1
    }

    public static var desktopCollectionBehavior: NSWindow.CollectionBehavior {
        [.canJoinAllSpaces, .stationary, .ignoresCycle]
    }

    public init(
        displayID: CGDirectDisplayID,
        frame: CGRect,
        backingScaleFactor: CGFloat = 1.0,
        windowLevel: Int = ScreenWindowSpec.desktopWindowLevel,
        ignoresMouseEvents: Bool = true,
        collectionBehaviorRawValue: UInt = ScreenWindowSpec.desktopCollectionBehavior.rawValue
    ) {
        self.displayID = displayID
        self.frame = frame
        self.backingScaleFactor = max(1.0, backingScaleFactor)
        self.windowLevel = windowLevel
        self.ignoresMouseEvents = ignoresMouseEvents
        self.collectionBehaviorRawValue = collectionBehaviorRawValue
    }
}

/// Diff result for reconciling desktop windows when displays are connected, removed, or resized.
public struct ScreenReconciliationDiff: Equatable, Sendable {
    public let toAdd: [ScreenWindowSpec]
    public let toUpdate: [ScreenWindowSpec]
    public let toRemove: Set<CGDirectDisplayID>

    public static func compute(
        existing: [CGDirectDisplayID: ScreenWindowSpec],
        current: [ScreenWindowSpec]
    ) -> ScreenReconciliationDiff {
        var toAdd: [ScreenWindowSpec] = []
        var toUpdate: [ScreenWindowSpec] = []
        var seen = Set<CGDirectDisplayID>()

        for spec in current {
            seen.insert(spec.displayID)
            if let old = existing[spec.displayID] {
                if old != spec {
                    toUpdate.append(spec)
                }
            } else {
                toAdd.append(spec)
            }
        }

        let toRemove = Set(existing.keys).subtracting(seen)
        return ScreenReconciliationDiff(toAdd: toAdd, toUpdate: toUpdate, toRemove: toRemove)
    }
}
