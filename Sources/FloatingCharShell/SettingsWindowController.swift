import AppKit
import SwiftUI

/// Hosts `MenuBarView` in a persistent macOS Inspector window so users can tune
/// HD sliders and browse wallpapers without the menu bar popover auto-dismissing.
@MainActor
public final class SettingsWindowController {
    private var window: NSWindow?
    private let coordinator: WallpaperCoordinator

    public init(coordinator: WallpaperCoordinator) {
        self.coordinator = coordinator
    }

    public func showInspector() {
        NSApp.activate(ignoringOtherApps: true)
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let contentView = MenuBarView(coordinator: coordinator, onPopOut: nil)
        let hosting = NSHostingController(rootView: contentView)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Floating-Char Inspector"
        win.isReleasedWhenClosed = false
        win.level = .floating
        win.contentMinSize = NSSize(width: 340, height: 480)
        win.contentViewController = hosting
        win.center()
        win.makeKeyAndOrderFront(nil)
        window = win
    }

    public func close() {
        window?.close()
        window = nil
    }
}
