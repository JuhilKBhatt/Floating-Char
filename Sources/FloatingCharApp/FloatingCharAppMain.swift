import AppKit
import Darwin
import FloatingCharMedia
import FloatingCharShell
import SwiftUI

@main
enum FloatingCharEntrypoint {
    static func main() async {
        if CommandLine.arguments.contains("--matte-worker") {
            let code = await BiRefNetWorkerCLI.run(arguments: CommandLine.arguments)
            Darwin.exit(code)
        }
        await MainActor.run {
            FloatingCharGUIApp.main()
        }
    }
}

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

struct FloatingCharGUIApp: App {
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
