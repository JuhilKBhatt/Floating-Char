import Foundation

/// Typed errors emitted by the media detection and decoding pipeline.
public enum MediaError: Error, Equatable, LocalizedError, Sendable {
    case fileNotFound(String)
    case unsupportedFormat(String)
    case corruptMedia(String)
    case zeroDimensions
    case noVideoTrack
    case metalAllocationFailed

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            "Media file not found: \(path)"
        case .unsupportedFormat(let ext):
            "Unsupported media format: \(ext.isEmpty ? "unknown" : ext)"
        case .corruptMedia(let detail):
            "Failed to decode media: \(detail)"
        case .zeroDimensions:
            "Media has zero width or height."
        case .noVideoTrack:
            "Video file does not contain a readable video track."
        case .metalAllocationFailed:
            "Failed to allocate a Metal texture for media frame."
        }
    }
}
