import Testing

@testable import SDImportCore

@Suite("Sidecar associator")
struct SidecarAssociatorTests {
    @Test("groups a Sony video with metadata and its thumbnail", arguments: ["C0001.JPG", "C0001T01.JPG"])
    func groupsVideoSidecarsAcrossCameraFolders(thumbnail: String) throws {
        let video = jobFile(
            id: 1,
            relativePath: "PRIVATE/M4ROOT/CLIP/C0001.MP4",
            mediaKind: .video
        )
        let xml = jobFile(
            id: 2,
            relativePath: "PRIVATE/M4ROOT/CLIP/C0001.XML",
            mediaKind: .unsupported
        )
        let preview = jobFile(
            id: 3,
            relativePath: "PRIVATE/M4ROOT/THMBNL/\(thumbnail)",
            mediaKind: .photo,
            size: 100_000
        )

        let result = SidecarAssociator().associate(files: [preview, video, xml])
        let group = try #require(result.groups.first)

        #expect(result.groups.count == 1)
        #expect(group.video.id == video.id)
        #expect(group.sidecars.map(\.id) == [xml.id, preview.id])
        #expect(result.unassociated.isEmpty)
    }

    @Test("the Sony thumbnail suffix only matches a clip in the same camera folder")
    func confinesSonyThumbnailMatchingToItsCameraFolder() {
        let files = [
            jobFile(id: 1, relativePath: "CAMERA1/PRIVATE/M4ROOT/CLIP/C0001.MP4", mediaKind: .video),
            jobFile(id: 2, relativePath: "CAMERA2/PRIVATE/M4ROOT/THMBNL/C0001T01.JPG", mediaKind: .photo),
            jobFile(id: 3, relativePath: "CAMERA1/DCIM/C0001T01.JPG", mediaKind: .photo)
        ]
        #expect(SidecarAssociator().videoPreviewJPEGPaths(in: files).isEmpty)
    }

    @Test("a RAW and JPEG pair stays a photo pair even beside a same-stem video")
    func preservesRAWPhotoPairs() {
        let jpeg = jobFile(id: 2, relativePath: "DCIM/IMG_1000.JPG", mediaKind: .photo, size: 240_000)
        let files = [
            jobFile(id: 1, relativePath: "DCIM/IMG_1000.MP4", mediaKind: .video),
            jpeg,
            jobFile(id: 3, relativePath: "DCIM/IMG_1000.ARW", mediaKind: .photo)
        ]
        #expect(SidecarAssociator().videoPreviewJPEGPaths(in: files).isEmpty)
        #expect(SidecarAssociator().associate(files: files).groups.isEmpty)
    }

    @Test("does not guess when duplicate video stems make a cross-folder sidecar ambiguous")
    func leavesAmbiguousSidecarUngrouped() {
        let files = [
            jobFile(id: 1, relativePath: "DAY1/C0001.MP4", mediaKind: .video),
            jobFile(id: 2, relativePath: "DAY2/C0001.MP4", mediaKind: .video),
            jobFile(id: 3, relativePath: "META/C0001.XML", mediaKind: .unsupported)
        ]

        let result = SidecarAssociator().associate(files: files)

        #expect(result.groups.isEmpty)
        #expect(result.unassociated.map(\.id) == [3])
    }
}

private func jobFile(
    id: Int64,
    relativePath: String,
    mediaKind: MediaKind,
    size: Int64 = 10
) -> JobFileRecord {
    let filename = String(relativePath.split(separator: "/").last ?? "")
    return JobFileRecord(
        id: id,
        jobID: "job-1",
        sourcePath: "/Volumes/CARD/\(relativePath)",
        relativePath: relativePath,
        filename: filename,
        ext: ".\(filename.split(separator: ".").last?.lowercased() ?? "")",
        size: size,
        modificationDateString: "2026-04-29T12:00:00Z",
        mediaKind: mediaKind,
        fingerprint: nil,
        captureDate: "2026-04-29",
        decision: .new,
        destinationDirectory: nil,
        plannedDestinationPath: nil,
        copyStatus: .pending
    )
}
