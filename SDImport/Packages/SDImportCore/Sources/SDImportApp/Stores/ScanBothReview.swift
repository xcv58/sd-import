import Foundation
import SDImportCore

struct ScanBothReview {
    struct Source {
        let files: [JobFileRecord]
        let history: [Int64: ImportHistoryMatch]
        let photoCount: Int
        let videoCount: Int
        let supportFileCount: Int

        init(files: [JobFileRecord], history: [Int64: ImportHistoryMatch]) {
            self.files = files
            self.history = history
            let recordings = Insta360ClipDetector().groups(files: files)
            let recordingPaths = Set(recordings.flatMap { $0.files.map(\.sourcePath) })
            let standalone = files.filter { !recordingPaths.contains($0.sourcePath) }
            let videoPreviewJPEGPaths = SidecarAssociator().videoPreviewJPEGPaths(in: files)
            photoCount = standalone.count {
                $0.mediaKind == .photo && $0.decision != .unsupported && !videoPreviewJPEGPaths.contains($0.sourcePath)
            }
            videoCount = recordings.count + standalone.count { $0.mediaKind == .video && $0.decision != .unsupported }
            supportFileCount = standalone.count {
                MediaFileHeuristics.isOptionalVideoSupportFile($0, videoPreviewJPEGPaths: videoPreviewJPEGPaths)
            }
        }
    }

    struct VolumePlan {
        let rows: [ImportPreviewRow]
        let totals: ImportPreviewTotals
        let destinations: [ImportPreviewDestination]
        let confirmation: ScanBothSession.Confirmation?

        var paths: [String] { destinations.map(\.path) }

        var hasConflict: Bool {
            rows.contains { $0.disposition.attention == .blocking }
        }

        func displayRows(isSkipped: Bool, needsRescan: Bool) -> [ImportPreviewRow] {
            guard isSkipped || needsRescan else { return rows }
            return rows.map { row in
                guard needsRescan || row.willCopy || row.isUncheckedForCopy || row.isIncludedByFileSelection
                    || row.disposition.attention >= .attention else { return row }
                return ImportPreviewRow(
                    id: row.id, filename: row.filename, date: row.date,
                    modificationDateString: row.modificationDateString, mediaKind: row.mediaKind,
                    sourcePath: row.sourcePath, destinationPath: nil, disposition: needsRescan ? .notReady : .excluded,
                    visualGroupID: row.visualGroupID, visualGroupKind: row.visualGroupKind,
                    willCopy: false, size: row.size, reimportRequested: false, photoPairDate: row.photoPairDate
                )
            }
        }
    }

    var shootName: String
    var mediaSelection: ImportMediaSelection
    var folderGrouping: ImportFolderGrouping
    var includeSidecars = false
    var fileSelection = ImportFileSelectionDraft()
    var sources: [UUID: Source] = [:]
    var volumes: [UUID: VolumePlan] = [:]
    var sessions: [ImportPlanSession] = []
    var hiddenSessions: [String: ImportPlanSession] = [:]
    var blockingMessage: RelocalizableMessage?

    mutating func relocalizeBlockingMessage(from previous: AppLanguage, to selected: AppLanguage) {
        blockingMessage = blockingMessage?.relocalized(from: previous, to: selected)
    }

    var destinationLayout: ImportDestinationLayout {
        mediaSelection == .videosOnly ? .footageBackup : .singleLibrary
    }

    func footerMessage(in session: ScanBothSession, folderFeedback: String?, rescanError: SDImportError?) -> String? {
        let disconnect = session.disconnectMessage
        if let rescanError {
            let access = folderFeedback ?? rescanError.localizedDescription
            return [disconnect, access].compactMap { $0 }.joined(separator: "\n")
        }
        return disconnect ?? folderFeedback ?? blockingMessage?.text
    }

    func queuedEntries(in session: ScanBothSession) -> [ScanBothSession.Entry] {
        session.entries.filter {
            $0.awaitsImport && !session.isDisconnected($0) && (volumes[$0.id]?.totals.copyFiles ?? 0) > 0
        }
    }

    func totals(
        in session: ScanBothSession, including includes: (ScanBothSession.Entry) -> Bool = { _ in true }
    ) -> ImportPreviewTotals {
        queuedEntries(in: session).filter(includes).compactMap { volumes[$0.id]?.totals }.reduce(.empty) { total, volume in
            ImportPreviewTotals(
                copyFiles: total.copyFiles + volume.copyFiles,
                skippedFiles: total.skippedFiles + volume.skippedFiles,
                copyBytes: total.copyBytes + volume.copyBytes,
                knownFiles: total.knownFiles + volume.knownFiles
            )
        }
    }
}
