import Foundation

enum ImportPlanExclusion: String {
    case planOptions = "excluded_by_import_selection"
    case fileSelection = "excluded_by_review_selection"
}

public struct ImportSkippedBreakdown: Equatable, Sendable {
    public internal(set) var leftOutBySelection = 0
    public internal(set) var outsideImportPlan = 0
    public internal(set) var alreadyPresent = 0
    public internal(set) var alreadyImported = 0
    public internal(set) var other = 0

    public var total: Int { leftOutBySelection + outsideImportPlan + alreadyPresent + alreadyImported + other }
}

public struct ImportReceiptTotals: Equatable, Sendable {
    public let copiedFiles: Int
    public let copiedBytes: Int64
    public let skippedBreakdown: ImportSkippedBreakdown
    public var skippedFiles: Int { skippedBreakdown.total }
    public let failedFiles: Int

    public init(files: [JobFileRecord]) {
        let recordingCounts = RecordingAwareScanSummary.counts(files: files)
        copiedFiles = recordingCounts.importedFiles
        copiedBytes = files.reduce(Int64(0)) { total, file in
            file.copyStatus == .copied ? total + file.size : total
        }
        skippedBreakdown = recordingCounts.skippedBreakdown
        failedFiles = recordingCounts.failedFiles
    }

    public static func forReviewedPlan(
        files: [JobFileRecord], plans: [ImportFilePlan], invalidatingDestinationMatchesAt paths: Set<String> = []
    ) -> Self {
        let reviewedFiles = zip(files, plans).map { file, plan in
            guard let update = plan.update else { return file }
            let knownSource = update.knownSource ?? (update.decision == .known ? file.knownSource : nil)
            let lostMatch = knownSource == .destination && update.plannedDestinationPath.map(paths.contains) == true
            return JobFileRecord(
                id: file.id, jobID: file.jobID, sourcePath: file.sourcePath, relativePath: file.relativePath,
                filename: file.filename, ext: file.ext, size: file.size,
                modificationDateString: file.modificationDateString,
                modificationTimeEpochSeconds: file.modificationTimeEpochSeconds, mediaKind: file.mediaKind,
                fingerprint: file.fingerprint, captureDate: file.captureDate, decision: lostMatch ? .new : update.decision,
                knownSource: lostMatch ? nil : knownSource, destinationDirectory: update.destinationDirectory,
                plannedDestinationPath: update.plannedDestinationPath,
                copyStatus: lostMatch ? .pending : update.copyStatus, error: lostMatch ? nil : update.error,
                portableReceiptOverride: update.portableReceiptOverride ?? file.portableReceiptOverride,
                reimportRequested: file.reimportRequested
            )
        }
        return Self(files: reviewedFiles)
    }
}
