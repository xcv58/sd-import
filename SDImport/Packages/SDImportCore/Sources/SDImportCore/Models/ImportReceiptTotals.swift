import Foundation

enum ImportPlanExclusion: String {
    case planOptions = "excluded_by_import_selection"
    case fileSelection = "excluded_by_review_selection"
}

public struct ImportSkippedBreakdown: Equatable, Sendable {
    public internal(set) var leftOutBySelection = 0
    public internal(set) var outsideImportPlan = 0
    public internal(set) var alreadyPresent = 0
    public internal(set) var other = 0

    public var total: Int { leftOutBySelection + outsideImportPlan + alreadyPresent + other }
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
}
