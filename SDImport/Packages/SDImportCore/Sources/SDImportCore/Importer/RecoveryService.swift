import Darwin
import Foundation

public struct RecoverySummary: Hashable, Codable, Sendable {
    public let recoveredJobs: Int
    public let removedPartFiles: Int
    public let inaccessibleRecoveryFolder: URL?
    public let inaccessibleRecoveryFile: URL?

    public init(recoveredJobs: Int, removedPartFiles: Int, inaccessibleRecoveryFolder: URL? = nil,
                inaccessibleRecoveryFile: URL? = nil) {
        self.recoveredJobs = recoveredJobs
        self.removedPartFiles = removedPartFiles
        self.inaccessibleRecoveryFolder = inaccessibleRecoveryFolder
        self.inaccessibleRecoveryFile = inaccessibleRecoveryFile
    }

    public var accessError: SDImportError? {
        if let inaccessibleRecoveryFolder { return .recoveryFolderUnavailable(inaccessibleRecoveryFolder) }
        return inaccessibleRecoveryFile.map(SDImportError.recoveryFileUnavailable)
    }
}

public struct RecoveryService {
    private let fileManager: FileManager
    private let jobRepository: JobRepository
    private let portableReceiptsEnabled: Bool

    public init(
        fileManager: FileManager = .default, jobRepository: JobRepository, portableReceiptsEnabled: Bool = false
    ) {
        self.fileManager = fileManager
        self.jobRepository = jobRepository
        self.portableReceiptsEnabled = portableReceiptsEnabled
    }

    @discardableResult
    public func recoverInterruptedImports() throws -> RecoverySummary {
        jobRepository.removeFinishedRollbackMarkers()
        let interruptedJobs = try jobRepository.interruptedImportJobs()
        var removedPartFiles = 0

        var recoveredJobs = 0
        var inaccessibleRecoveryFolder: URL?
        var inaccessibleRecoveryFile: URL?
        for job in interruptedJobs {
            guard let outcome = try jobRepository.withImportLock(jobID: job.id, {
                try recoverJobWhileLocked(jobID: job.id)
            }), outcome.recovered else {
                continue
            }
            switch outcome.blockingError {
            case .recoveryFolderUnavailable(let folder):
                inaccessibleRecoveryFolder = inaccessibleRecoveryFolder ?? folder
            case .recoveryFileUnavailable(let file):
                inaccessibleRecoveryFile = inaccessibleRecoveryFile ?? file
            case nil: recoveredJobs += 1
            default: break
            }
            removedPartFiles += outcome.removedPartFiles
        }

        return RecoverySummary(recoveredJobs: recoveredJobs, removedPartFiles: removedPartFiles,
                               inaccessibleRecoveryFolder: inaccessibleRecoveryFolder, inaccessibleRecoveryFile: inaccessibleRecoveryFile)
    }

    public func recoverInterruptedImport(
        jobID: String, preparation: Insta360RescanRecovery.Preparation? = nil
    ) throws {
        guard let selected = try jobRepository.withImportLock(jobID: jobID, {
            try recoverJobWhileLocked(jobID: jobID)
        }) else {
            throw SDImportError.invalidArgument(L10n.tr("Finish the current scan or import first"))
        }
        if let error = selected.blockingError { throw error }
        // Older attempts are supplemental. A busy job keeps its journal for later recovery.
        for previous in preparation?.earlierAttempts ?? [] {
            try Task.checkCancellation()
            _ = try jobRepository.withImportLock(jobID: previous.jobID) {
                try recoverJobWhileLocked(jobID: previous.jobID, attemptIDs: previous.attemptIDs)
            }
        }
    }

    struct JobRecovery {
        var recovered = false
        var removedPartFiles = 0
        var unavailableFileID: Int64?
        var blockingError: SDImportError?
        var needsReview = false
        var resumedReviewedCopy = false
        var portableReceiptPending = false
        var copiedSourcePaths: [String] = []
    }

    func recoverJobWhileLocked(jobID: String, attemptIDs: Set<UUID>? = nil) throws -> JobRecovery {
        var outcome = JobRecovery()
        guard let (job, finalization) = try jobRepository.fetchJobForRecovery(id: jobID) else { return outcome }
        let allAttempts = try jobRepository.copyAttempts(jobID: jobID)
        let attempts = attemptIDs.map { ids in allAttempts.filter { ids.contains($0.id) } } ?? allAttempts
        outcome.recovered = (job.status == .importing && (attemptIDs == nil || !attempts.isEmpty))
            || attempts.contains { $0.localCopyCommitted != true }
            || (finalization == .totals && attemptIDs == nil)
        if outcome.recovered, finalization != .totals {
            // The last copy journal may disappear before totals or either report are saved.
            try jobRepository.beginRecoveryFinalization(jobID: jobID)
        }

        for stored in attempts {
            let attempt = try jobRepository.recoverCopyRollback(stored)
            if attempt.localCopyCommitted == true {
                if !replayPortableReceipt(attempt) { outcome.portableReceiptPending = true }
                continue
            }
            outcome.resumedReviewedCopy = outcome.resumedReviewedCopy || attempt.requiresDestinationReview == true
            let disposition: CopyRecoveryDisposition
            do {
                disposition = try inspectInterruptedCopy(attempt)
            } catch {
                outcome.unavailableFileID = attempt.fileID
                continue
            }
            switch disposition {
            case .unavailable:
                outcome.unavailableFileID = attempt.fileID
            case .blocked(let error):
                outcome.blockingError = outcome.blockingError ?? error
                outcome.unavailableFileID = attempt.fileID
                try jobRepository.updateFileCopyStatus(
                    id: attempt.fileID, status: .pending,
                    error: error.localizedDescription, completedAt: nil
                )
            case .requiresFileReview(let warning):
                outcome.needsReview = true
                try jobRepository.rejectUnverifiedCopy(
                    attempt, needsDestinationReview: true, cleanupWarning: warning
                )
            case .unverifiedDestination(let removedStaging):
                outcome.removedPartFiles += removedStaging ? 1 : 0
                let needsReview = attempt.destinationDirectory == nil || attempt.requiresDestinationReview == true
                outcome.needsReview = outcome.needsReview || needsReview
                try jobRepository.rejectUnverifiedCopy(attempt, needsDestinationReview: needsReview)
            case .published:
                try jobRepository.commitCopyAttempt(
                    attempt, requireReviewForRemainingFiles: attempt.requiresDestinationReview == true
                )
                outcome.copiedSourcePaths.append(attempt.sourcePath)
                if !replayPortableReceipt(attempt) { outcome.portableReceiptPending = true }
            case .retry(let removedStaging):
                outcome.removedPartFiles += removedStaging ? 1 : 0
                let reviewRequired = attempt.requiresDestinationReview == true
                outcome.needsReview = outcome.needsReview || reviewRequired
                try jobRepository.discardCopyAttempt(attempt, needsDestinationReview: reviewRequired, clearPendingError: true)
            }
        }

        guard outcome.recovered else {
            if finalization == .reports { rewriteRecoveryReports(for: job) }
            return outcome
        }
        try jobRepository.resetPendingFilesAfterInterruption(jobID: jobID)
        let files = try jobRepository.fetchJobFiles(jobID: jobID)
        let hasOtherPendingCopies = attemptIDs.map { ids in
            allAttempts.contains { $0.localCopyCommitted != true && !ids.contains($0.id) }
        } ?? false
        let fullyCopied = outcome.unavailableFileID == nil
            && !outcome.needsReview
            && !hasOtherPendingCopies
            && files.contains { $0.copyStatus == .copied }
            && !files.contains(where: \.isPendingImport)
        try jobRepository.refreshImportTotals(
            jobID: jobID, finalStatus: fullyCopied ? .imported : .failed,
            completedAt: attempts.isEmpty && job.status != .importing ? job.completedAt ?? Date() : Date(),
            needsDestinationReview: fullyCopied ? false : (outcome.needsReview ? true : nil)
        )
        rewriteRecoveryReports(for: job)
        return outcome
    }

    private func rewriteRecoveryReports(for job: ImportJob) {
        guard job.summaryMarkdownPath != nil || job.summaryJSONPath != nil else { return }
        try? ReportWriter(fileManager: fileManager).rewriteReports(jobID: job.id, jobRepository: jobRepository)
    }

    private func replayPortableReceipt(_ attempt: ImportCopyAttempt) -> Bool {
        guard portableReceiptsEnabled, let receipt = attempt.portableReceipt else { return true }
        do {
            guard try receipt.replay(
                sourcePath: attempt.sourcePath, copiedDigest: attempt.staged?.digest ?? attempt.directCopyDigest
            ) else { return false }
            try jobRepository.discardCopyAttempt(attempt)
            return true
        } catch {
            return false
        }
    }

    private enum CopyRecoveryDisposition {
        case unavailable
        case blocked(SDImportError)
        case requiresFileReview(SDImportError)
        case unverifiedDestination(removedStaging: Bool)
        case published
        case retry(removedStaging: Bool)
    }

    private func inspectInterruptedCopy(_ attempt: ImportCopyAttempt) throws -> CopyRecoveryDisposition {
        let directory = attempt.destination.deletingLastPathComponent()
        // A legacy journal without a parent identity can report a visible name, but cannot
        // establish ownership or safely open, rename or remove the entry.
        guard let recorded = attempt.destinationDirectory else {
            do {
                if try CopyEngine.fileInfo(at: attempt.destination) != nil {
                    return .requiresFileReview(.unconfirmedCopyAt(attempt.destination))
                }
                return .unverifiedDestination(removedStaging: false)
            } catch SDImportError.fileSystemError(_, _, let code) where code == EACCES || code == EPERM {
                guard let denied = directoryDenyingTraversal(at: directory) else { return .unavailable }
                return .blocked(.recoveryFolderUnavailable(denied))
            }
        }
        let parent: OpenImportDestination
        do {
            guard let current = try ImportCopyDirectoryIdentity(reading: directory), recorded.matches(current),
                  let opened = try OpenImportDestination(opening: directory, identity: current) else { return .unavailable }
            parent = opened
        } catch SDImportError.fileSystemError(_, _, let code) where code == EACCES || code == EPERM {
            // A folder may deny reading its attributes even though it allows traversal.
            return .blocked(.recoveryFolderUnavailable(directoryDenyingTraversal(at: directory) ?? directory))
        }
        defer { withExtendedLifetime(parent) {} }

        if let rollback = try inspectRollback(attempt, directoryFD: parent.descriptor) {
            return rollback
        }
        let final = try CopyEngine.fileInfo(at: attempt.destination, directoryFD: parent.descriptor)
        let staging = try CopyEngine.fileInfo(at: attempt.staging, directoryFD: parent.descriptor)
        // A complete direct or reviewed output can still have been cancelled after its last
        // byte. Only an exclusive rename past the final cancellation check proves acceptance.
        if final != nil, attempt.acceptedOnRename != true,
           staging == nil || attempt.directCopyDigest != nil || attempt.reservedDestination != nil {
            return .requiresFileReview(.unconfirmedCopyAt(attempt.destination))
        }
        if staging == nil, final != nil {
            if try CopyEngine.publishedFileMatches(attempt, directoryFD: parent.descriptor) {
                return .published
            }

            // Retain negative verification so a later metadata-only check cannot accept this file.
            if attempt.staged != nil || attempt.reservedDestination != nil {
                return .unverifiedDestination(removedStaging: false)
            }
        }

        if let staging, let final, let verified = attempt.staged {
            guard attempt.stagingIdentity?.matches(staging) == true else {
                return .unverifiedDestination(removedStaging: false)
            }
            if case .skip = ConflictResolver(fileManager: fileManager).resolveDestination(
                candidate: attempt.destination, expectedFingerprint: attempt.fingerprint, allowsRename: false
            ), try CopyEngine.readDigest(at: attempt.destination, identity: ImportCopyFileIdentity(final))
                != verified.digest {
                return .unverifiedDestination(removedStaging: try removeOwnedStaging(attempt))
            }
        }

        return .retry(removedStaging: try removeOwnedStaging(attempt))
    }

    private func directoryDenyingTraversal(at directory: URL) -> URL? {
        var candidate = directory
        var denied: URL?
        while access(candidate.path, X_OK) == -1, errno == EACCES || errno == EPERM {
            denied = candidate
            guard candidate.path != "/" else { break }
            candidate.deleteLastPathComponent()
        }
        return denied
    }

    private func inspectRollback(_ attempt: ImportCopyAttempt, directoryFD: Int32) throws -> CopyRecoveryDisposition? {
        let name = ImportCopyAttempt.recoveryDirectoryName(for: attempt.id)
        let folder = attempt.claimedDestination.deletingLastPathComponent()
        let recoveryFD = openat(directoryFD, name, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if recoveryFD >= 0 {
            defer { close(recoveryFD) }
            do {
                if try CopyEngine.fileInfo(at: attempt.claimedDestination, directoryFD: recoveryFD) != nil {
                    return .requiresFileReview(.copyPreservedAt(attempt.claimedDestination))
                }
            } catch SDImportError.fileSystemError(_, _, let code) where code == EACCES || code == EPERM {
                if let denied = directoryDenyingTraversal(at: folder) {
                    return .blocked(.recoveryFolderUnavailable(denied))
                }
                return .blocked(.recoveryFileUnavailable(attempt.claimedDestination))
            } catch let error as SDImportError {
                return .blocked(error)
            }
            // Older versions created this folder before moving the public file. Persist that
            // evidence before removing the folder in case recovery itself is interrupted.
            if attempt.rollbackRequested != true {
                var rollback = attempt
                rollback.rollbackRequested = true
                try jobRepository.markCopyStaged(rollback)
            }
            _ = unlinkat(directoryFD, name, AT_REMOVEDIR) // Only removes an empty folder.
        } else {
            let code = errno
            guard code == ENOENT || code == ENOTDIR || code == ELOOP else {
                if code == EACCES || code == EPERM {
                    return .blocked(.recoveryFolderUnavailable(directoryDenyingTraversal(at: folder) ?? folder))
                }
                return .blocked(.fileSystemError(operation: "open recovery directory", path: folder.path, code: code))
            }
            guard attempt.rollbackRequested == true else { return nil }
        }

        if try CopyEngine.fileInfo(at: attempt.destination, directoryFD: directoryFD) != nil {
            return .requiresFileReview(.partialCopyMayRemain(attempt.destination))
        }
        return .retry(removedStaging: false)
    }

    private func removeOwnedStaging(_ attempt: ImportCopyAttempt) throws -> Bool {
        guard attempt.destinationIsAccessible() else {
            throw SDImportError.missingDestinationDirectory(attempt.fileID)
        }
        guard let identity = attempt.stagingIdentity,
              let current = try CopyEngine.fileInfo(at: attempt.staging),
              identity.matches(current) else {
            return false
        }
        try fileManager.removeItem(at: attempt.staging)
        return true
    }
}
