import Foundation

public struct ImportPreviewSessionFilter: Sendable {
    public init() {}

    public func visibleSessions(
        files: [JobFileRecord],
        plans: [ImportFilePlan],
        sessions: [ImportPlanSession],
        importMediaSelection: ImportMediaSelection,
        organizationPreset: ImportOrganizationPreset,
        folderGrouping: ImportFolderGrouping = .byDay
    ) -> [ImportPlanSession] {
        let countsByDate = sessionCounts(
            files: files,
            plans: plans,
            importMediaSelection: importMediaSelection,
            organizationPreset: organizationPreset,
            folderGrouping: folderGrouping
        )

        return sessions.compactMap { session in
            guard let counts = countsByDate[session.date], counts.total > 0 else {
                return nil
            }

            return ImportPlanSession(
                date: session.date,
                label: session.label,
                photoCount: counts.photoCount,
                videoCount: counts.videoCount,
                unsupportedCount: counts.unsupportedCount,
                includePhotos: session.includePhotos,
                includeVideos: session.includeVideos,
                includeSidecars: session.includeSidecars
            )
        }
    }

    private func sessionCounts(
        files: [JobFileRecord],
        plans: [ImportFilePlan],
        importMediaSelection: ImportMediaSelection,
        organizationPreset: ImportOrganizationPreset,
        folderGrouping: ImportFolderGrouping
    ) -> [String: SessionCounts] {
        var countsByDate: [String: SessionCounts] = [:]
        let videoPreviewJPEGPaths = organizationPreset == .footageBackup
            ? SidecarAssociator().videoPreviewJPEGPaths(in: files) : []
        let plansBySourcePath = Dictionary(
            uniqueKeysWithValues: zip(files, plans).map { ($0.sourcePath, $1) }
        )
        let insta360Groups = Insta360ClipDetector().groups(files: files)
        let groupedSourcePaths = Set(insta360Groups.flatMap { $0.files.map(\.sourcePath) })

        for group in insta360Groups {
            guard let master = group.masterFiles.first,
                  group.files.contains(where: { file in
                      guard let plan = plansBySourcePath[file.sourcePath] else {
                          return false
                      }
                      return isVisibleInSessionEditor(
                          file: file,
                          plan: plan,
                          importMediaSelection: importMediaSelection,
                          organizationPreset: organizationPreset,
                          folderGrouping: folderGrouping
                      )
                  }) else {
                continue
            }
            let date = ImportPlanBuilder.sessionDate(for: master)
            countsByDate[date, default: SessionCounts()].videoCount += 1
        }

        let photoPairDates = PhotoPairDetector().reviewDates(files: files)
        for (file, plan) in zip(files, plans) {
            guard !groupedSourcePaths.contains(file.sourcePath) else {
                continue
            }
            guard isVisibleInSessionEditor(
                file: file,
                plan: plan,
                importMediaSelection: importMediaSelection,
                organizationPreset: organizationPreset,
                folderGrouping: folderGrouping
            ) else {
                continue
            }

            let date = photoPairDates[file.sourcePath] ?? ImportPlanBuilder.sessionDate(for: file)
            var counts = countsByDate[date, default: SessionCounts()]
            if videoPreviewJPEGPaths.contains(file.sourcePath) {
                counts.unsupportedCount += 1
            } else {
                switch file.mediaKind {
                case .photo:
                    counts.photoCount += 1
                case .video:
                    counts.videoCount += 1
                case .unsupported:
                    counts.unsupportedCount += 1
                }
            }
            countsByDate[date] = counts
        }

        return countsByDate
    }

    private func isVisibleInSessionEditor(
        file: JobFileRecord,
        plan: ImportFilePlan,
        importMediaSelection: ImportMediaSelection,
        organizationPreset: ImportOrganizationPreset,
        folderGrouping: ImportFolderGrouping
    ) -> Bool {
        // Keep the date's own disabled options available for undo. Files left out in
        // Choose Files or Choose Dates can be restored in those selection controls.
        if plan.isExcludedByFileSelection || (folderGrouping == .oneShootFolder && plan.isDeferredByDestinationMatch) {
            return false
        }
        if plan.willCopy {
            return true
        }

        switch plan.disposition {
        case .filenameConflict:
            return true
        case .alreadyExists, .noDestination:
            // The shoot's date range must stay stable when its destination changes.
            return folderGrouping == .oneShootFolder
        case .excluded:
            break
        default:
            return false
        }

        switch file.mediaKind {
        case .photo:
            guard organizationPreset != .footageBackup else {
                return false
            }
            return importMediaSelection.includes(.photo)
        case .video:
            return importMediaSelection.includes(.video)
        case .unsupported:
            return organizationPreset == .footageBackup
        }
    }
}

private struct SessionCounts {
    var photoCount = 0
    var videoCount = 0
    var unsupportedCount = 0

    var total: Int {
        photoCount + videoCount + unsupportedCount
    }
}
