import AppKit
import Darwin
import FloatingCharCore
import FloatingCharMedia
import FloatingCharShell
import SwiftUI

@main
struct FloatingCharEntrypoint {
    @MainActor
    static func main() {
        if CommandLine.arguments.contains("--matte-worker") {
            let args = CommandLine.arguments
            Task.detached(priority: .userInitiated) {
                let code = await BiRefNetWorkerCLI.run(arguments: args)
                Darwin.exit(code)
            }
            dispatchMain()
        }
        FCLog.info(
            "App",
            "Launching Floating-Char v\(AppVersion.marketing) (\(AppVersion.build)) pid=\(ProcessInfo.processInfo.processIdentifier) exe=\(Bundle.main.executableURL?.path ?? "unknown")"
        )
        FloatingCharGUIApp.main()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = WallpaperCoordinator()
    lazy var settingsWindowController = SettingsWindowController(coordinator: coordinator)

    func applicationDidFinishLaunching(_ notification: Notification) {
        FCLog.info("App", "applicationDidFinishLaunching — setting activation policy .accessory")
        NSApp.setActivationPolicy(.accessory)
        NSApp.applicationIconImage = BrandLogo.appIconImage()
        coordinator.start()
        Task { @MainActor in
            FCLog.info("App", "MainActor async task executor is live and responsive")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        FCLog.info("App", "applicationWillTerminate — shutting down coordinator")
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
