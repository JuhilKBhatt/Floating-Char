import AppKit
import FloatingCharShell
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}

@main
struct FloatingCharApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var coordinator = WallpaperCoordinator()

    var body: some Scene {
        MenuBarExtra("Floating-Char", systemImage: "textformat.abc") {
            MenuBarView(coordinator: coordinator)
                .onAppear {
                    coordinator.start()
                }
        }
        .menuBarExtraStyle(.window)
    }
}
