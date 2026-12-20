import AppKit
import FloatingCharShell
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = WallpaperCoordinator()
    lazy var settingsWindowController = SettingsWindowController(coordinator: coordinator)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.applicationIconImage = BrandLogo.appIconImage()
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
        MenuBarExtra {
            MenuBarView(
                coordinator: appDelegate.coordinator,
                onPopOut: { appDelegate.settingsWindowController.showInspector() }
            )
        } label: {
            Image(nsImage: BrandLogo.menuBarIcon)
                .accessibilityLabel("Floating-Char")
        }
        .menuBarExtraStyle(.window)
    }
}
