import Foundation
import ServiceManagement

/// Manages automatic launch at login:
/// - Uses `SMAppService.mainApp` when running inside a proper `.app` bundle.
/// - Uses a per-user LaunchAgent plist (`com.floatingchar.app.plist`) when running as a standalone SwiftPM executable.
public final class LaunchAtLoginManager {
    public static let agentLabel = "com.floatingchar.app"

    private let launchAgentsDirectory: URL
    private let executablePath: String
    private let isAppBundle: Bool

    public var plistURL: URL {
        launchAgentsDirectory.appendingPathComponent("\(Self.agentLabel).plist")
    }

    public var backendLabel: String {
        isAppBundle ? "Login Item" : "LaunchAgent"
    }

    public init(
        launchAgentsDirectory: URL? = nil,
        executablePath: String? = nil,
        isAppBundle: Bool? = nil
    ) {
        let defaultAgentsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        self.launchAgentsDirectory = launchAgentsDirectory ?? defaultAgentsDir
        self.executablePath = executablePath ?? (Bundle.main.executableURL?.path ?? CommandLine.arguments[0])
        self.isAppBundle = isAppBundle ?? (Bundle.main.bundleURL.pathExtension == "app")
    }

    public var isEnabled: Bool {
        if isAppBundle {
            return SMAppService.mainApp.status == .enabled
        }
        return FileManager.default.fileExists(atPath: plistURL.path)
    }

    public func setEnabled(_ enabled: Bool) throws {
        if isAppBundle {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return
        }

        let fm = FileManager.default
        if enabled {
            try fm.createDirectory(at: launchAgentsDirectory, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": Self.agentLabel,
                "ProgramArguments": [executablePath],
                "RunAtLoad": true,
                "KeepAlive": false,
                "ProcessType": "Interactive"
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
        } else if fm.fileExists(atPath: plistURL.path) {
            try fm.removeItem(at: plistURL)
        }
    }
}
