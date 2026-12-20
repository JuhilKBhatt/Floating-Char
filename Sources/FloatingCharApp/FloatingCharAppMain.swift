import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}

@main
struct FloatingCharApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("Floating-Char", systemImage: "textformat.abc") {
            Text("Floating-Char")
            Button("Quit") { NSApp.terminate(nil) }
        }
        .menuBarExtraStyle(.window)
    }
}
