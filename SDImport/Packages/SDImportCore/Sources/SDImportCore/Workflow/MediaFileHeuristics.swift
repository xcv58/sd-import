import Foundation

public enum MediaFileHeuristics {
    private static let videoPreviewJPEGThresholdBytes: Int64 = 1_000_000

    static func isVideoPreviewJPEGCandidate(_ file: JobFileRecord) -> Bool {
        guard file.mediaKind == .photo, file.size < videoPreviewJPEGThresholdBytes else {
            return false
        }
        let ext = file.ext.lowercased(with: Locale(identifier: "en_US_POSIX"))
        return ext == ".jpg" || ext == ".jpeg"
    }

    public static func isOptionalVideoSupportFile(
        _ file: JobFileRecord, videoPreviewJPEGPaths: Set<String>
    ) -> Bool {
        let ext = file.ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        return ext != "lrv" && (file.mediaKind == .unsupported || videoPreviewJPEGPaths.contains(file.sourcePath))
    }
}
