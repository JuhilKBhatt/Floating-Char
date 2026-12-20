import FloatingCharCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Classifies local media URLs into `.photo`, `.gif`, or `.video`.
public enum MediaSourceDetector {
    public static func detect(url: URL) throws -> MediaKind {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaError.fileNotFound(url.lastPathComponent)
        }

        let ext = url.pathExtension.lowercased()
        let resourceType = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: ext)

        if let type = resourceType {
            if type.conforms(to: .movie) || type.conforms(to: .video) || type.conforms(to: .mpeg4Movie) || type.conforms(to: .quickTimeMovie) {
                return .video
            }

            if type.conforms(to: .gif) {
                if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                   CGImageSourceGetCount(source) > 1 {
                    return .gif
                }
                if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                   CGImageSourceGetCount(source) == 1 {
                    return .photo
                }
                throw MediaError.corruptMedia(url.lastPathComponent)
            }

            if type.conforms(to: .image) {
                return .photo
            }
        }

        throw MediaError.unsupportedFormat(ext)
    }
}
