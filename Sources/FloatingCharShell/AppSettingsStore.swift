import FloatingCharCore
import Foundation

/// Persists `ASCIIVisualConfig`, multi-display selection/mode, and primary + per-display
/// media URLs (via security-scoped bookmarks with path fallback) in `UserDefaults`.
public final class AppSettingsStore {
    private static let configKey = "floatingChar.visualConfig"
    private static let displaySelectionKey = "floatingChar.displaySelection"
    private static let bookmarkKey = "floatingChar.mediaBookmark"
    private static let pathFallbackKey = "floatingChar.mediaPathFallback"
    private static let perDisplayBookmarksKey = "floatingChar.perDisplayMediaBookmarks"
    private static let perDisplayPathsKey = "floatingChar.perDisplayMediaPaths"
    private static let originalWallpapersKey = "floatingChar.originalWallpapers"
    private static let primaryPresetKey = "floatingChar.primaryPreset"
    private static let perDisplayPresetsKey = "floatingChar.perDisplayPresets"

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

    // MARK: - Primary Media URL

    public func saveMediaURL(_ url: URL?) {
        guard let url else {
            defaults.removeObject(forKey: Self.bookmarkKey)
            defaults.removeObject(forKey: Self.pathFallbackKey)
            return
        }

        // Always retain plain path fallback so switching between signed .app and unsigned `swift run` works.
        defaults.set(url.path, forKey: Self.pathFallbackKey)
        if let bookmark = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            defaults.set(bookmark, forKey: Self.bookmarkKey)
        } else {
            defaults.removeObject(forKey: Self.bookmarkKey)
        }
    }

    public func loadMediaURL() -> (url: URL, isSecurityScoped: Bool)? {
        if let bookmark = defaults.data(forKey: Self.bookmarkKey),
           let resolved = resolveBookmark(bookmark, onStale: { [weak self] url in
               self?.saveMediaURL(url)
           }) {
            return (resolved, true)
        }

        if let path = defaults.string(forKey: Self.pathFallbackKey),
           FileManager.default.fileExists(atPath: path) {
            return (URL(fileURLWithPath: path), false)
        }

        return nil
    }

    // MARK: - Per-Display Media URLs

    public func savePerDisplayMediaURL(_ url: URL?, forDisplayUUID uuid: String) {
        var bookmarks = defaults.dictionary(forKey: Self.perDisplayBookmarksKey) as? [String: Data] ?? [:]
        var paths = defaults.dictionary(forKey: Self.perDisplayPathsKey) as? [String: String] ?? [:]

        guard let url else {
            bookmarks.removeValue(forKey: uuid)
            paths.removeValue(forKey: uuid)
            defaults.set(bookmarks, forKey: Self.perDisplayBookmarksKey)
            defaults.set(paths, forKey: Self.perDisplayPathsKey)
            return
        }

        // Always retain plain path fallback so switching between signed .app and unsigned `swift run` works.
        paths[uuid] = url.path
        if let bookmark = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            bookmarks[uuid] = bookmark
        } else {
            bookmarks.removeValue(forKey: uuid)
        }

        defaults.set(bookmarks, forKey: Self.perDisplayBookmarksKey)
        defaults.set(paths, forKey: Self.perDisplayPathsKey)
    }

    public func loadPerDisplayMediaURLs() -> [String: (url: URL, isSecurityScoped: Bool)] {
        let bookmarks = defaults.dictionary(forKey: Self.perDisplayBookmarksKey) as? [String: Data] ?? [:]
        let paths = defaults.dictionary(forKey: Self.perDisplayPathsKey) as? [String: String] ?? [:]
        var result: [String: (url: URL, isSecurityScoped: Bool)] = [:]

        for (uuid, data) in bookmarks {
            if let resolved = resolveBookmark(data, onStale: { [weak self] url in
                self?.savePerDisplayMediaURL(url, forDisplayUUID: uuid)
            }) {
                result[uuid] = (resolved, true)
            }
        }

        for (uuid, path) in paths where result[uuid] == nil {
            if FileManager.default.fileExists(atPath: path) {
                result[uuid] = (URL(fileURLWithPath: path), false)
            }
        }

        return result
    }

    public func clearAllPerDisplayMediaURLs() {
        defaults.removeObject(forKey: Self.perDisplayBookmarksKey)
        defaults.removeObject(forKey: Self.perDisplayPathsKey)
    }

    // MARK: - Built-in Wallpaper Presets

    public func savePrimaryPreset(_ preset: BuiltInWallpaperPreset?) {
        if let preset {
            defaults.set(preset.rawValue, forKey: Self.primaryPresetKey)
        } else {
            defaults.removeObject(forKey: Self.primaryPresetKey)
        }
    }

    public func loadPrimaryPreset() -> BuiltInWallpaperPreset? {
        guard let raw = defaults.string(forKey: Self.primaryPresetKey) else { return nil }
        return BuiltInWallpaperPreset(rawValue: raw)
    }

    public func savePerDisplayPreset(_ preset: BuiltInWallpaperPreset?, forDisplayUUID uuid: String) {
        var saved = defaults.dictionary(forKey: Self.perDisplayPresetsKey) as? [String: String] ?? [:]
        if let preset {
            saved[uuid] = preset.rawValue
        } else {
            saved.removeValue(forKey: uuid)
        }
        defaults.set(saved, forKey: Self.perDisplayPresetsKey)
    }

    public func loadPerDisplayPresets() -> [String: BuiltInWallpaperPreset] {
        let saved = defaults.dictionary(forKey: Self.perDisplayPresetsKey) as? [String: String] ?? [:]
        var result: [String: BuiltInWallpaperPreset] = [:]
        for (uuid, raw) in saved {
            if let preset = BuiltInWallpaperPreset(rawValue: raw) {
                result[uuid] = preset
            }
        }
        return result
    }

    public func clearAllPerDisplayPresets() {
        defaults.removeObject(forKey: Self.perDisplayPresetsKey)
    }

    // MARK: - Original System Wallpapers (Lock Screen Sync Restore)

    public func saveOriginalWallpaperPath(_ path: String?, forDisplayUUID uuid: String) {
        var saved = defaults.dictionary(forKey: Self.originalWallpapersKey) as? [String: String] ?? [:]
        if let path {
            saved[uuid] = path
        } else {
            saved.removeValue(forKey: uuid)
        }
        defaults.set(saved, forKey: Self.originalWallpapersKey)
    }

    public func loadOriginalWallpaperPaths() -> [String: String] {
        defaults.dictionary(forKey: Self.originalWallpapersKey) as? [String: String] ?? [:]
    }

    private func resolveBookmark(_ data: Data, onStale: (URL) -> Void) -> URL? {
        var isStale = false
        if let resolved = try? URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            if isStale {
                onStale(resolved)
            }
            return resolved
        }
        isStale = false
        if let resolved = try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            if isStale {
                onStale(resolved)
            }
            return resolved
        }
        return nil
    }
}
