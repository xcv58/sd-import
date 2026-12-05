import Foundation

public struct MediaClassifier: Sendable {
    static let rawPhotoExtensions: Set<String> = [
        ".dng",
        ".raw",
        ".cr2",
        ".cr3",
        ".nef",
        ".arw",
        ".raf"
    ]

    public static let photoExtensions = rawPhotoExtensions.union([".jpg", ".jpeg", ".heif", ".heic"])

    public static let videoExtensions: Set<String> = [
        ".mp4",
        ".mov",
        ".avi",
        ".mkv",
        ".insv"
    ]

    public static let ignoredCameraIndexFilenames: Set<String> = [
        "database.bin",
        "mediapro.xml"
    ]

    public init() {}

    public func shouldIgnore(filename: String) -> Bool {
        Self.ignoredCameraIndexFilenames.contains(filename.lowercased(with: Locale(identifier: "en_US_POSIX")))
    }

    public func classify(extension ext: String) -> MediaKind {
        let normalized = ext.lowercased()
        if Self.photoExtensions.contains(normalized) {
            return .photo
        }
        if Self.videoExtensions.contains(normalized) {
            return .video
        }
        return .unsupported
    }

    public func classify(url: URL) -> MediaKind {
        classify(extension: "." + url.pathExtension)
    }
}
