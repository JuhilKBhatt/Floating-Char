import FloatingCharCore
import Foundation

/// Persists `ASCIIVisualConfig` and the selected media URL (via security-scoped bookmark) in `UserDefaults`.
public final class AppSettingsStore {
    private static let configKey = "floatingChar.visualConfig"
    private static let displaySelectionKey = "floatingChar.displaySelection"
    private static let bookmarkKey = "floatingChar.mediaBookmark"
    private static let pathFallbackKey = "floatingChar.mediaPathFallback"

    private let defaults: UserDefaults
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func loadConfig() -> ASCIIVisualConfig {
        guard let data = defaults.data(forKey: Self.configKey),
              let decoded = try? decoder.decode(ASCIIVisualConfig.self, from: data) else {
            return ASCIIVisualConfig()
        }
        return decoded
    }

    public func saveConfig(_ config: ASCIIVisualConfig) {
        guard let data = try? encoder.encode(config) else { return }
        defaults.set(data, forKey: Self.configKey)
    }

    public func resetConfig() -> ASCIIVisualConfig {
        let fresh = ASCIIVisualConfig()
        defaults.removeObject(forKey: Self.configKey)
        return fresh
    }

    public func loadDisplaySelection() -> DisplaySelectionConfig {
        guard let data = defaults.data(forKey: Self.displaySelectionKey),
              let decoded = try? decoder.decode(DisplaySelectionConfig.self, from: data) else {
            return DisplaySelectionConfig()
        }
        return decoded
    }

    public func saveDisplaySelection(_ selection: DisplaySelectionConfig) {
        guard let data = try? encoder.encode(selection) else { return }
        defaults.set(data, forKey: Self.displaySelectionKey)
    }

    public func resetDisplaySelection() -> DisplaySelectionConfig {
        let fresh = DisplaySelectionConfig()
        defaults.removeObject(forKey: Self.displaySelectionKey)
        return fresh
    }

    /// Saves a security-scoped bookmark for `url` when possible, with a path fallback for non-sandboxed runs.
    public func saveMediaURL(_ url: URL?) {
        guard let url else {
            defaults.removeObject(forKey: Self.bookmarkKey)
            defaults.removeObject(forKey: Self.pathFallbackKey)
            return
        }

        if let bookmark = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            defaults.set(bookmark, forKey: Self.bookmarkKey)
            defaults.removeObject(forKey: Self.pathFallbackKey)
        } else {
            defaults.removeObject(forKey: Self.bookmarkKey)
            defaults.set(url.path, forKey: Self.pathFallbackKey)
        }
    }

    /// Resolves the saved media URL and returns whether the caller owns a security-scoped access token.
    public func loadMediaURL() -> (url: URL, isSecurityScoped: Bool)? {
        if let bookmark = defaults.data(forKey: Self.bookmarkKey) {
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale {
                    saveMediaURL(resolved)
                }
                return (resolved, true)
            }
        }

        if let path = defaults.string(forKey: Self.pathFallbackKey),
           FileManager.default.fileExists(atPath: path) {
            return (URL(fileURLWithPath: path), false)
        }

        return nil
    }
}
