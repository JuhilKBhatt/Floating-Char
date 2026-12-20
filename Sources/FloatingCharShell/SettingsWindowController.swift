import AppKit
import SwiftUI

/// Hosts `MenuBarView` in a native macOS Sonoma/Sequoia translucent Inspector window
/// with full-size content view, native vibrancy, and an optional Keep-on-Top pin toggle.
@MainActor
public final class SettingsWindowController {
    private var window: NSWindow?
    private let coordinator: WallpaperCoordinator
    private var isAlwaysOnTop = true

    public init(coordinator: WallpaperCoordinator) {
        self.coordinator = coordinator
    }

    public func showInspector() {
        NSApp.activate(ignoringOtherApps: true)
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 670),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Floating-Char"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.level = isAlwaysOnTop ? .floating : .normal
        win.contentMinSize = NSSize(width: 364, height: 520)

        let visualEffect = NSVisualEffectView(frame: win.contentLayoutRect)
        visualEffect.material = .popover
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.autoresizingMask = [.width, .height]

        let hosting = NSHostingView(rootView: makeInspectorRoot())
        hosting.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(hosting)

        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: visualEffect.topAnchor, constant: 24),
            hosting.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
            hosting.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor)
        ])

        win.contentView = visualEffect
        win.center()
        win.makeKeyAndOrderFront(nil)
        window = win
    }

    private func makeInspectorRoot() -> MenuBarView {
        MenuBarView(
            coordinator: coordinator,
            onPopOut: nil,
            isAlwaysOnTop: isAlwaysOnTop,
            onToggleAlwaysOnTop: { [weak self] in
                self?.toggleAlwaysOnTop()
            }
        )
    }

    private func toggleAlwaysOnTop() {
        isAlwaysOnTop.toggle()
        window?.level = isAlwaysOnTop ? .floating : .normal
        if let hosting = window?.contentView?.subviews.first as? NSHostingView<MenuBarView> {
            hosting.rootView = makeInspectorRoot()
        }
    }

    public func close() {
        window?.close()
        window = nil
    }
}
