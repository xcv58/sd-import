import Foundation

public struct MediaSidecarGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let video: JobFileRecord
    public let sidecars: [JobFileRecord]

    public init(id: String, video: JobFileRecord, sidecars: [JobFileRecord]) {
        self.id = id
        self.video = video
        self.sidecars = sidecars
    }
}

public struct SidecarAssociationResult: Equatable, Sendable {
    public let groups: [MediaSidecarGroup]
    public let unassociated: [JobFileRecord]

    public init(groups: [MediaSidecarGroup], unassociated: [JobFileRecord]) {
        self.groups = groups
        self.unassociated = unassociated
    }
}

public struct SidecarAssociator: Sendable {
    public init() {}

    public func videoPreviewJPEGPaths(in files: [JobFileRecord]) -> Set<String> {
        let videos = files.filter { $0.mediaKind == .video }
        guard !videos.isEmpty else { return [] }
        let videosByStem = Dictionary(grouping: videos, by: associationStem)
        return Set(matchedJPEGs(in: files, videosByStem: videosByStem).keys)
    }

    public func associate(files: [JobFileRecord]) -> SidecarAssociationResult {
        let videos = files.filter { $0.mediaKind == .video }
        let candidates = files.filter {
            $0.mediaKind == .unsupported || MediaFileHeuristics.isVideoPreviewJPEGCandidate($0)
        }
        let videosByStem = Dictionary(grouping: videos, by: associationStem)
        let jpegMatches = matchedJPEGs(in: files, videosByStem: videosByStem)
        var sidecarsByVideo: [String: [JobFileRecord]] = [:]
        var unassociated: [JobFileRecord] = []

        for candidate in candidates {
            let matchingVideos = videosByStem[associationStem(candidate)] ?? []
            let video: JobFileRecord?
            if candidate.mediaKind == .photo {
                video = jpegMatches[candidate.sourcePath]
            } else if matchingVideos.count == 1 {
                video = matchingVideos[0]
            } else {
                let directory = normalizedDirectory(candidate)
                let sameDirectoryVideos = matchingVideos.filter { normalizedDirectory($0) == directory }
                video = sameDirectoryVideos.count == 1 ? sameDirectoryVideos[0] : nil
            }
            guard let video else {
                unassociated.append(candidate)
                continue
            }
            sidecarsByVideo[video.sourcePath, default: []].append(candidate)
        }

        let groups = videos.compactMap { video -> MediaSidecarGroup? in
            guard let sidecars = sidecarsByVideo[video.sourcePath], !sidecars.isEmpty else {
                return nil
            }
            return MediaSidecarGroup(
                id: video.sourcePath,
                video: video,
                sidecars: sidecars.sorted(by: Self.fileOrder)
            )
        }
        .sorted { Self.fileOrder($0.video, $1.video) }

        return SidecarAssociationResult(
            groups: groups,
            unassociated: unassociated.sorted(by: Self.fileOrder)
        )
    }

    private func matchedJPEGs(
        in files: [JobFileRecord], videosByStem: [String: [JobFileRecord]]
    ) -> [String: JobFileRecord] {
        guard !videosByStem.isEmpty else { return [:] }
        let candidates = files.filter(MediaFileHeuristics.isVideoPreviewJPEGCandidate)
        guard !candidates.isEmpty else { return [:] }
        let pairedPhotos = Set(PhotoPairDetector().groups(files: files).filter(\.isPair)
            .flatMap(\.jpegFiles).map(\.sourcePath))

        var matches: [String: JobFileRecord] = [:]
        for jpeg in candidates where !pairedPhotos.contains(jpeg.sourcePath) {
            let directory = normalizedDirectory(jpeg)
            let stem = associationStem(jpeg)
            let sameStem = videosByStem[stem, default: []]
            let sameDirectory = sameStem.filter { normalizedDirectory($0) == directory }
            if sameDirectory.count == 1 {
                matches[jpeg.sourcePath] = sameDirectory[0]
            } else if sameDirectory.isEmpty {
                // Sony writes THMBNL/C0001T01.JPG for CLIP/C0001.MP4 under M4ROOT.
                let previewFolder = URL(fileURLWithPath: jpeg.sourcePath).deletingLastPathComponent().standardizedFileURL
                let cameraFolder = previewFolder.deletingLastPathComponent()
                guard previewFolder.lastPathComponent.lowercased() == "thmbnl",
                      cameraFolder.lastPathComponent.lowercased() == "m4root" else {
                    continue
                }
                let thumbnailSuffix = "t01"
                let clipStems = stem.hasSuffix(thumbnailSuffix)
                    ? [stem, String(stem.dropLast(thumbnailSuffix.count))] : [stem]
                let siblingClips = clipStems.flatMap { videosByStem[$0, default: []] }.filter { clip in
                    let clipFolder = URL(fileURLWithPath: clip.sourcePath).deletingLastPathComponent().standardizedFileURL
                    return clipFolder.lastPathComponent.lowercased() == "clip"
                        && clipFolder.deletingLastPathComponent().path == cameraFolder.path
                }
                if siblingClips.count == 1 { matches[jpeg.sourcePath] = siblingClips[0] }
            }
        }
        return matches
    }

    private func associationStem(_ file: JobFileRecord) -> String {
        let relativePath = (file.relativePath ?? file.filename)
            .replacingOccurrences(of: "\\", with: "/")
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
        let url = URL(fileURLWithPath: relativePath)
        return url.deletingPathExtension().lastPathComponent
    }

    private func normalizedDirectory(_ file: JobFileRecord) -> String {
        let relativePath = (file.relativePath ?? file.filename)
            .replacingOccurrences(of: "\\", with: "/")
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
        return URL(fileURLWithPath: relativePath).deletingLastPathComponent().path
    }

    private static func fileOrder(_ lhs: JobFileRecord, _ rhs: JobFileRecord) -> Bool {
        lhs.sourcePath.localizedStandardCompare(rhs.sourcePath) == .orderedAscending
    }
}
