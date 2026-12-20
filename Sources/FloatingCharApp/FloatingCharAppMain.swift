import AppKit
import FloatingCharShell
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = WallpaperCoordinator()
    lazy var settingsWindowController = SettingsWindowController(coordinator: coordinator)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        coordinator.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.shutdown()
    }
}

@main
struct FloatingCharApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("Floating-Char", systemImage: "textformat.abc") {
            MenuBarView(
                coordinator: appDelegate.coordinator,
                onPopOut: { appDelegate.settingsWindowController.showInspector() }
            )
        }
        .menuBarExtraStyle(.window)
    }
}
