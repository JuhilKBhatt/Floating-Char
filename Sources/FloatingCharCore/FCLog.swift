import Darwin
import Foundation
import os

/// Lightweight structured logger that streams live diagnostics to `stderr` (ideal for
/// `swift run FloatingCharApp`) and mirrors entries to macOS unified logging (`os.Logger`).
///
/// Suppressed automatically during test runs unless `FLOATING_CHAR_DEBUG=1` is set.
/// Set `FLOATING_CHAR_DEBUG=0` to silence `stderr` output in production terminal launches.
public enum FCLog {
    private static let subsystem = "com.floatingchar.app"
    private static let stderrEnabled: Bool = {
        let env = ProcessInfo.processInfo.environment
        if let flag = env["FLOATING_CHAR_DEBUG"] {
            return flag != "0" && flag.lowercased() != "false"
        }
        if env["XCTestConfigurationFilePath"] != nil { return false }
        if NSClassFromString("XCTestCase") != nil { return false }
        if CommandLine.arguments.contains(where: { $0.contains("PackageTests") || $0.contains("swift-testing") }) {
            return false
        }
        return true
    }()

    public static func info(_ category: String, _ message: String) {
        emit(level: "INFO", osType: .info, category: category, message: message)
    }

    public static func warn(_ category: String, _ message: String) {
        emit(level: "WARN", osType: .default, category: category, message: message)
    }

    public static func error(_ category: String, _ message: String) {
        emit(level: "ERROR", osType: .error, category: category, message: message)
    }

    private static func emit(level: String, osType: OSLogType, category: String, message: String) {
        let logger = Logger(subsystem: subsystem, category: category)
        logger.log(level: osType, "\(message, privacy: .public)")

        guard stderrEnabled else { return }
        let ts = timestampString()
        let line = "\(ts) [Floating-Char][\(level)][\(category)] \(message)\n"
        fputs(line, stderr)
        fflush(stderr)
    }

    private static func timestampString() -> String {
        var tv = timeval()
        gettimeofday(&tv, nil)
        var tm = tm()
        var sec = tv.tv_sec
        localtime_r(&sec, &tm)
        let ms = Int(tv.tv_usec / 1000)
        return String(format: "%02d:%02d:%02d.%03d", tm.tm_hour, tm.tm_min, tm.tm_sec, ms)
    }
}
