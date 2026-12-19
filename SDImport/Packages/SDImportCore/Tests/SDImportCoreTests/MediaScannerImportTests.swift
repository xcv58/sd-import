import Darwin
import Foundation
import GRDB
import Testing

@testable import SDImportCore

@Suite("MediaScanner and ImportEngine")
struct MediaScannerImportTests {
    @Test("a changed source behind an Already Exists approval stops the batch before any copy")
    func reviewsSourceBehindDestinationSkip() throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        let source = fixture.mountURL.appendingPathComponent("IMG_SKIP.JPG")
        let other = fixture.mountURL.appendingPathComponent("IMG_COPY.JPG")
        let bytes = Data("sample".utf8)
        try fixture.writeFile(source, bytes: bytes)
        try fixture.writeFile(other, bytes: Data("another file".utf8))
        let jobID = "destination-skip-mismatch"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        let existingPath = try #require(files.first { $0.filename == source.lastPathComponent }?.plannedDestinationPath)
        let existing = URL(fileURLWithPath: existingPath)
        try fixture.writeFile(existing, bytes: bytes)
        let plans = ImportPlanBuilder.plansForStoredImport(files: files)
        #expect(plans.contains { $0.disposition == .alreadyExists })
        #expect(plans.contains { $0.willCopy })
        let approval = try #require(ReviewedImportDestinations(plans: plans))
        let engine = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            reviewedDestinations: approval
        )
        try fm.removeItem(at: source)
        #expect(throws: SDImportError.reviewedSourceChanged) {
            _ = try engine.importFiles(preparing: {
                try fixture.jobRepository.updateJobImportPlan(
                    jobID: jobID, destinationRoots: nil, updates: plans.compactMap(\.update)
                )
            }, jobID: jobID, requiresReviewedDestinations: true)
        }
        #expect(try fm.contentsOfDirectory(atPath: existing.deletingLastPathComponent().path) == [existing.lastPathComponent])
    }

    @Test("an Already Exists file is rechecked before the next volume can start", arguments: [false, true])
    func rechecksApprovedDestinationSkip(replaceWithSameMetadata: Bool) throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_SKIP.JPG")
        let pending = fixture.mountURL.appendingPathComponent("IMG_COPY.JPG")
        let previousBytes = Data("previous copy".utf8)
        try fixture.writeFile(source, bytes: previousBytes)
        try fixture.writeFile(pending, bytes: Data("new copy".utf8))
        let jobID = "late-destination-skip-mismatch"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        let priorPath = try #require(files.first { $0.filename == source.lastPathComponent }?.plannedDestinationPath)
        let prior = URL(fileURLWithPath: priorPath)
        try fixture.writeFile(prior, bytes: previousBytes)
        let plans = ImportPlanBuilder.plansForStoredImport(files: files)
        #expect(plans.contains { $0.disposition == .alreadyExists })
        #expect(plans.contains { $0.willCopy })
        let engine = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            destinationSpaceChecker: DestinationSpaceChecker(capacityProvider: { path in
                try FileManager.default.removeItem(at: prior)
                if replaceWithSameMetadata {
                    try Data(repeating: 0, count: previousBytes.count).write(to: prior)
                    try FileManager.default.setAttributes(
                        [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: prior.path
                    )
                }
                return try DestinationSpaceChecker.fileSystemCapacity(for: path)
            }),
            reviewedDestinations: try #require(ReviewedImportDestinations(plans: plans))
        )
        #expect(throws: SDImportError.reviewedDestinationChanged) {
            _ = try engine.importFiles(preparing: {
                try fixture.jobRepository.updateJobImportPlan(
                    jobID: jobID, destinationRoots: nil, updates: plans.compactMap(\.update)
                )
            }, jobID: jobID, requiresReviewedDestinations: true)
        }
        let updated = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        #expect(updated.first { $0.filename == pending.lastPathComponent }?.copyStatus == .copied)
        #expect(try fixture.jobRepository.fetchJob(id: jobID)?.status == .importedWithErrors)
    }

    @Test("a history exclusion is rechecked after copying", arguments: [false, true])
    func rechecksApprovedHistorySkip(removeLedger: Bool) throws {
        let fixture = try Fixture()
        let known = fixture.mountURL.appendingPathComponent("IMG_KNOWN.JPG")
        let new = fixture.mountURL.appendingPathComponent("IMG_NEW.JPG")
        let historyBytes = Data("already imported".utf8)
        try fixture.writeFile(known, bytes: historyBytes)
        try fixture.writeFile(new, bytes: Data("new copy".utf8))
        let ledger = PortableImportReceiptLedger(sourceRootURL: fixture.mountURL)
        try ledger.append(identity: PortableFileIdentity(
            size: Int64(historyBytes.count), modificationTimeEpochSeconds: 1_700_000_000,
            relativePath: known.lastPathComponent
        ))
        let jobID = "history-skip-changed-during-copy"
        var sources: [String: ReviewedFileIdentity] = [:]
        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: jobID, portableReceiptsEnabled: true),
            recordReviewedSource: { sources[$0] = $1 }
        )
        let files = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        #expect(files.first { $0.filename == known.lastPathComponent }?.knownSource == .portableLedger)
        let plans = ImportPlanBuilder.plansForStoredImport(files: files)
        let engine = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            portableReceiptsEnabled: true,
            reviewedDestinations: try #require(ReviewedImportDestinations(plans: plans)), reviewedSourceFiles: sources
        )
        var invalidated = false
        let expected: SDImportError = removeLedger ? .reviewedDestinationChanged : .reviewedSourceChanged
        #expect(throws: expected) {
            _ = try engine.importFiles(jobID: jobID, requiresReviewedDestinations: true, onProgress: { progress in
                guard progress.importedFiles == 1, !invalidated else { return }
                do {
                    try FileManager.default.removeItem(at: removeLedger ? ledger.ledgerURL : known)
                    invalidated = true
                } catch {
                    Issue.record("Could not invalidate the history exclusion: \(error)")
                }
            })
        }
        #expect(invalidated)
        #expect(try fixture.jobRepository.fetchJobFiles(jobID: jobID)
            .first { $0.filename == new.lastPathComponent }?.copyStatus == .copied)
        #expect(try fixture.jobRepository.fetchJob(id: jobID)?.status == .importedWithErrors)
    }

    @Test("a reviewed copy can use a write-and-search destination", .enabled(if: geteuid() != 0))
    func copiesIntoWriteOnlyDestination() throws {
        let fixture = try Fixture()
        let bytes = Data("sample".utf8)
        try fixture.writeFile(fixture.mountURL.appendingPathComponent("IMG_0001.JPG"), bytes: bytes)
        let jobID = "reviewed-write-only-destination"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        let path = try #require(files.first?.plannedDestinationPath)
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #require(chmod(directory.path, 0o300) == 0)
        defer { _ = chmod(directory.path, 0o700) }
        let plans = ImportPlanBuilder.plansForStoredImport(files: files)
        let engine = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            reviewedDestinations: try #require(ReviewedImportDestinations(plans: plans))
        )
        let result = try engine.importFiles(jobID: jobID, requiresReviewedDestinations: true)
        #expect(result.importedFiles == 1)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bytes)
    }

    @Test("moving a destination before or after publication leaves no unrecorded copy", arguments: [false, true])
    func pinsReviewedDestinationAfterJournal(moveAfterPublication: Bool) throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        let source = fixture.mountURL.appendingPathComponent("IMG_0001.JPG")
        try fixture.writeFile(source, bytes: Data("sample".utf8))
        let jobID = "approved-directory-moved"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        let directoryPath = try #require(files.first?.destinationDirectory)
        let finalPath = try #require(files.first?.plannedDestinationPath)
        let directory = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let moved = fixture.rootURL.appendingPathComponent("renamed-destination")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let plans = ImportPlanBuilder.plansForStoredImport(files: files)
        let approval = try #require(ReviewedImportDestinations(plans: plans))
        let engine = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            reviewedDestinations: approval
        )
        var movedDirectory = false
        #expect(throws: SDImportError.reviewedDestinationChanged) {
            _ = try engine.importFiles(jobID: jobID, requiresReviewedDestinations: true, shouldCancel: {
                guard !movedDirectory,
                      moveAfterPublication ? fm.fileExists(atPath: finalPath)
                          : (try? fixture.jobRepository.copyAttempts(jobID: jobID).isEmpty) == false else {
                    return false
                }
                do {
                    try fm.moveItem(at: directory, to: moved)
                    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
                    movedDirectory = true
                } catch {
                    Issue.record("Could not replace the destination fixture: \(error)")
                }
                return false
            })
        }
        #expect(movedDirectory)
        #expect(try fm.contentsOfDirectory(atPath: directory.path).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: moved.path).isEmpty)
        #expect(try !fixture.jobRepository.hasUnresolvedCopies(jobID: jobID))
    }

    @Test("an approved folder created by the first copy remains pinned between files")
    func remembersMaterializedDestination() throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        for name in ["first.jpg", "second.jpg"] {
            try fixture.writeFile(fixture.mountURL.appendingPathComponent(name), bytes: Data(name.utf8))
        }
        let summary = try fixture.scanner.scan(fixture.scanRequest(jobID: "materialized-directory"))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: summary.jobID)
        let plans = ImportPlanBuilder.plansForStoredImport(files: files)
        let directory = URL(fileURLWithPath: try #require(files.first?.destinationDirectory), isDirectory: true)
        let moved = fixture.rootURL.appendingPathComponent("moved")
        #expect(!fm.fileExists(atPath: directory.path))
        let engine = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            reviewedDestinations: try #require(ReviewedImportDestinations(plans: plans))
        )
        var replaced = false
        #expect(throws: SDImportError.reviewedDestinationChanged) {
            _ = try engine.importFiles(jobID: summary.jobID, requiresReviewedDestinations: true, onProgress: { progress in
                guard !replaced, progress.importedFiles == 1 else { return }
                do {
                    try fm.moveItem(at: directory, to: moved)
                    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
                    replaced = true
                } catch {
                    Issue.record("Could not replace the new destination: \(error)")
                }
            })
        }
        #expect(replaced)
        #expect(try fm.contentsOfDirectory(atPath: moved.path).count == 1)
        #expect(try fm.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("a new common parent is tracked across both confirmed plans")
    func remembersMaterializedParent() throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        let alias = fixture.rootURL.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: fixture.photosURL)
        let parent = fixture.photosURL.appendingPathComponent("Shoot", isDirectory: true)
        let photos = parent.appendingPathComponent("Photos", isDirectory: true)
        let videos = alias.appendingPathComponent("Shoot/Video", isDirectory: true)
        let firstPlan = ImportFilePlan(
            update: nil, willCopy: true, disposition: .copy,
            destinationPath: photos.appendingPathComponent("first.jpg").path
        )
        let secondPlan = ImportFilePlan(
            update: nil, willCopy: true, disposition: .copy,
            destinationPath: videos.appendingPathComponent("second.mp4").path
        )
        let secondApproval = try #require(ReviewedImportDestinations(plans: [secondPlan]))
        let firstApproval = try #require(ReviewedImportDestinations(plans: [firstPlan]))
            .sharingMaterializedDirectories(with: [secondApproval])
        try fm.createDirectory(at: photos, withIntermediateDirectories: true)
        let opened = try #require(ImportCopyDirectoryIdentity(at: photos))
        #expect(firstApproval.remember(opened, at: photos))
        #expect(secondApproval.matches())

        try fm.moveItem(at: parent, to: fixture.rootURL.appendingPathComponent("Archived"))
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        #expect(!secondApproval.matches())
        let freshApproval = try #require(ReviewedImportDestinations(plans: [secondPlan]))
        #expect(freshApproval.matches())
    }

    @Test("loss of an earlier approved output folder stops an otherwise completed batch job")
    func rechecksEveryOutputDirectoryBeforeSuccess() throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        let photo = fixture.mountURL.appendingPathComponent("IMG_0001.JPG")
        let video = fixture.mountURL.appendingPathComponent("VID_0001.MP4")
        try fixture.writeFile(photo, bytes: Data("sample photo".utf8))
        try fixture.writeFile(video, bytes: Data("sample video".utf8))
        let summary = try fixture.scanner.scan(fixture.scanRequest(jobID: "two-reviewed-output-directories"))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: summary.jobID)
        let photoPath = try #require(files.first { $0.filename == photo.lastPathComponent }?.destinationDirectory)
        let scannedVideo = try #require(files.first { $0.filename == video.lastPathComponent })
        let videoPath = try #require(scannedVideo.destinationDirectory)
        try #require(photoPath != videoPath)
        let moved = fixture.rootURL.appendingPathComponent("ArchivedPhotos")
        let approval = try #require(ReviewedImportDestinations(plans: ImportPlanBuilder.plansForStoredImport(files: files)))
        let engine = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository, reviewedDestinations: approval
        )
        var didMove = false
        #expect(throws: SDImportError.reviewedDestinationChanged) {
            _ = try engine.importFiles(jobID: summary.jobID, requiresReviewedDestinations: true, onProgress: { progress in
                guard !didMove, progress.importedFiles == 1, progress.currentSourcePath == scannedVideo.sourcePath else { return }
                do {
                    try fm.moveItem(at: URL(fileURLWithPath: photoPath), to: moved)
                    didMove = true
                } catch {
                    Issue.record("Could not move the previously approved photo folder: \(error)")
                }
            })
        }
        #expect(didMove)
        #expect(try fm.contentsOfDirectory(atPath: moved.path) == [photo.lastPathComponent])
        #expect(try fm.contentsOfDirectory(atPath: videoPath) == [video.lastPathComponent])
        #expect(try fixture.jobRepository.fetchJob(id: summary.jobID)?.status == .importedWithErrors)
    }

    enum OutputChange: CaseIterable {
        case unchanged, editedInPlace, replaced
    }

    @Test("Scan Both cancellation removes only unchanged direct copies",
          arguments: [false, true], OutputChange.allCases)
    func cancelsReviewedDirectCopy(duringVerification: Bool, change: OutputChange) throws {
        try checkDirectCopyCancellation(reviewedFolders: true, duringVerification: duringVerification, change: change)
    }

    @Test("single-source cancellation removes only unchanged direct copies",
          arguments: [false, true], OutputChange.allCases)
    func cancelsSingleSourceDirectCopy(duringVerification: Bool, change: OutputChange) throws {
        try checkDirectCopyCancellation(reviewedFolders: false, duringVerification: duringVerification, change: change)
    }

    enum CleanupRestriction: CaseIterable {
        case unreadableOutput, cannotCreateRecoveryFolder
    }

    private func setDeniedAccess(_ permissions: String?, under folder: URL) throws {
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        if let permissions {
            chmod.arguments = ["+a", "user:\(NSUserName()) deny \(permissions)", folder.path]
        } else {
            chmod.arguments = ["-N", folder.path]
        }
        try chmod.run()
        chmod.waitUntilExit()
        try #require(chmod.terminationStatus == 0)
    }

    enum FinalizationInterruption: CaseIterable {
        case beforeTotals, betweenReports
    }

    @Test("restart finishes a retained file's totals and both saved reports after its copy journal is gone",
          arguments: FinalizationInterruption.allCases)
    func finishesInterruptedRecovery(_ interruption: FinalizationInterruption) throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture.rootURL) }
        let source = fixture.mountURL.appendingPathComponent("CLIP.MOV")
        try fixture.writeFile(source, bytes: Data([1, 2, 3]))
        let jobID = "recovery-finalization"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let file = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        var attempt = ImportCopyAttempt(
            id: UUID(), fileID: try #require(file.id), jobID: jobID, sourcePath: source.path,
            destinationPath: try #require(file.plannedDestinationPath),
            fingerprint: .compute(size: file.size, modificationDateString: file.modificationDateString)
        )
        let parent = attempt.destination.deletingLastPathComponent()
        let folder = attempt.claimedDestination.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([4, 5]).write(to: attempt.claimedDestination)
        attempt.destinationDirectory = try #require(ImportCopyDirectoryIdentity(at: parent))
        attempt.rollbackRequested = true
        try fixture.jobRepository.updateJobStatus(id: jobID, status: .importing)
        try fixture.jobRepository.beginCopyAttempt(attempt)

        let recovery = RecoveryService(jobRepository: fixture.jobRepository)
        let md = fixture.reportsURL.appendingPathComponent(jobID + ".md")
        let json = fixture.reportsURL.appendingPathComponent(jobID + ".json")
        let retained = SDImportError.copyPreservedAt(attempt.claimedDestination).localizedDescription
        func jsonWarning() throws -> String? {
            let data = try Data(contentsOf: json)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (object?["files"] as? [[String: Any]])?.first?["error"] as? String
        }
        do {
            try #require(chmod(folder.path, 0o600) == 0)
            defer { _ = chmod(folder.path, 0o700) }
            #expect(try recovery.recoverInterruptedImports().inaccessibleRecoveryFolder == folder)
            #expect(try fixture.jobRepository.fetchJob(id: jobID)?.status == .failed)
            #expect(try jsonWarning() == SDImportError.recoveryFolderUnavailable(folder).localizedDescription)
        }

        switch interruption {
        case .beforeTotals:
            try fixture.pool.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER interrupt_totals BEFORE UPDATE OF failed_files ON jobs
                    BEGIN SELECT RAISE(ABORT, 'interrupted before totals'); END
                    """)
            }
            #expect(throws: DatabaseError.self) { try recovery.recoverInterruptedImports() }
            try fixture.pool.write { try $0.execute(sql: "DROP TRIGGER interrupt_totals") }
            #expect(try fixture.jobRepository.fetchJob(id: jobID)?.failedFiles == 0)
        case .betweenReports:
            // Allow the JSON replacement but make the Markdown replacement fail.
            try fm.removeItem(at: md)
            try fm.createDirectory(at: md, withIntermediateDirectories: false)
            #expect(try recovery.recoverInterruptedImports().recoveredJobs == 1)
            #expect(try fixture.jobRepository.fetchJob(id: jobID)?.failedFiles == 1)
            #expect(try jsonWarning() == retained)
            #expect(try recovery.recoverInterruptedImports().recoveredJobs == 0)
            try fm.removeItem(at: md)
        }

        #expect(try fixture.jobRepository.copyAttempts(jobID: jobID).isEmpty)
        #expect(try fixture.jobRepository.fetchJobFiles(jobID: jobID).first?.error == retained)
        let restarted = JobRepository(pool: try DatabasePool(path: fixture.pool.path))
        #expect(try restarted.interruptedImportJobs().map(\.id) == [jobID])
        _ = try RecoveryService(jobRepository: restarted).recoverInterruptedImports()
        #expect(try restarted.interruptedImportJobs().isEmpty)
        #expect(try restarted.fetchJob(id: jobID)?.failedFiles == 1)
        #expect(try jsonWarning() == retained)
        let markdown = try String(contentsOf: md, encoding: .utf8)
        #expect(markdown.contains(retained))
        #expect(markdown.contains("- failed: `1`"))
        #expect(try Data(contentsOf: attempt.claimedDestination) == Data([4, 5]))
    }

    enum MarkerRestriction: CaseIterable {
        case none, creationDenied, deletionDenied
    }

    @Test("a busy SQLite writer cannot turn a cancelled copy into a successful import after restart",
          arguments: [false, true], MarkerRestriction.allCases)
    func preservesCancellationWithBusyDatabase(retainsFile: Bool, restriction: MarkerRestriction) throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture.rootURL) }
        let source = fixture.mountURL.appendingPathComponent("LOCKED.MOV")
        let chunk = 64 * 1024
        let original = Data(repeating: 7, count: 3 * chunk)
        try fixture.writeFile(source, bytes: original)
        let otherJobID = "unrelated-interrupted-job"
        if restriction == .deletionDenied {
            _ = try fixture.scanner.scan(fixture.scanRequest(jobID: otherJobID))
            try fixture.jobRepository.updateJobStatus(id: otherJobID, status: .importing)
            // Its normal import lock already exists before the directory becomes read-only.
            try #require(fixture.jobRepository.withImportLock(jobID: otherJobID) { true } == true)
        }
        let jobID = "cancel-during-writer-lock"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let file = try #require(try fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        let output = URL(fileURLWithPath: try #require(file.plannedDestinationPath))
        if retainsFile {
            let folder = output.deletingLastPathComponent()
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try setDeniedAccess("add_subdirectory", under: folder)
        }

        let engine = ImportEngine(jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
                                  copyEngine: CopyEngine(chunkSize: chunk, canRenameExclusively: { _ in false }))
        var configuration = Configuration()
        configuration.allowsUnsafeTransactions = true
        let writer = try DatabaseQueue(path: fixture.pool.path, configuration: configuration)
        let lockDirectory = URL(fileURLWithPath: fixture.pool.path).resolvingSymlinksInPath().appendingPathExtension("import-locks")
        defer { _ = chmod(lockDirectory.path, 0o700) }
        var held = false
        defer { if held { try? writer.writeWithoutTransaction { try $0.rollback() } } }
        do {
            _ = try engine.importFiles(jobID: jobID, shouldCancel: {
                if held { return true }
                guard (try? fixture.jobRepository.copyAttempts(jobID: jobID).first?.staged) != nil else { return false }
                do {
                    if restriction == .creationDenied {
                        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: lockDirectory.path)
                    }
                    try writer.writeWithoutTransaction { try $0.beginTransaction(.immediate) }
                    held = true
                } catch { Issue.record("Could not hold the competing SQLite transaction: \(error)") }
                return held
            })
            Issue.record("Expected the import to stop at cancellation")
        } catch {
            if retainsFile {
                guard case let SDImportError.cleanupHistoryUpdateFailed(warning, reason) = error else {
                    Issue.record("Expected a retained-file warning and a History write error, got \(error)")
                    return
                }
                #expect(warning == .partialCopyMayRemain(output))
                #expect(reason.contains("locked"))
            } else {
                #expect(error as? SDImportError == .cleanupHistoryPending)
            }
        }
        try #require(held)
        let attempt = try #require(try fixture.jobRepository.copyAttempts(jobID: jobID).first)
        #expect(attempt.rollbackRequested != true)
        let marker = lockDirectory.appendingPathComponent("rollback-" + attempt.id.uuidString)
        #expect(fm.fileExists(atPath: marker.path) == (restriction != .creationDenied))
        #expect(fm.fileExists(atPath: output.path) == retainsFile)
        if retainsFile { #expect(try Data(contentsOf: output) == original) }
        try writer.writeWithoutTransaction { try $0.rollback() }
        held = false
        switch restriction {
        case .none: break
        case .creationDenied:
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockDirectory.path)
        case .deletionDenied:
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: lockDirectory.path)
        }

        let restartedPool = try DatabasePool(path: fixture.pool.path)
        let restarted = JobRepository(pool: restartedPool)
        let recovery = RecoveryService(jobRepository: restarted)
        #expect(try recovery.recoverInterruptedImports().recoveredJobs == (restriction == .deletionDenied ? 2 : 1))
        if restriction == .deletionDenied {
            #expect(try restarted.fetchJob(id: otherJobID)?.status == .failed)
            #expect(fm.fileExists(atPath: marker.path))
            #expect(try recovery.recoverInterruptedImports().recoveredJobs == 0)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockDirectory.path)
        }
        #expect(try recovery.recoverInterruptedImports().recoveredJobs == 0)
        let recovered = try #require(try restarted.fetchJobFiles(jobID: jobID).first)
        #expect(recovered.copyStatus == (retainsFile ? .failed : .pending))
        if retainsFile {
            let warning: SDImportError = restriction == .creationDenied ? .unconfirmedCopyAt(output) : .partialCopyMayRemain(output)
            #expect(recovered.error == warning.localizedDescription)
            #expect(try restarted.isUnverifiedDestination(output))
        }
        #expect(try !DedupeRepository(pool: restartedPool).contains(attempt.fingerprint))
        #expect(try restarted.copyAttempts(jobID: jobID).isEmpty)
        #expect(try !fm.contentsOfDirectory(atPath: lockDirectory.path).contains { $0.contains(attempt.id.uuidString) })
        #expect(try Data(contentsOf: source) == original)
    }

    @Test("cancellation reports a retained file and recovery never imports it",
          arguments: CleanupRestriction.allCases)
    func reportsRetainedCopyAfterCancellation(_ restriction: CleanupRestriction) throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture.rootURL) }
        let source = fixture.mountURL.appendingPathComponent("CLIP.MOV")
        let chunk = 64 * 1024
        let original = Data(repeating: 1, count: 3 * chunk)
        try fixture.writeFile(source, bytes: original)
        let jobID = "cancel-permission"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let file = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        let output = URL(fileURLWithPath: try #require(file.plannedDestinationPath))
        let folder = output.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        // Apply a fixed ACL before the import. The destination remains writable in both cases.
        let deny = restriction == .unreadableOutput ? "read,file_inherit,only_inherit" : "add_subdirectory"
        try setDeniedAccess(deny, under: folder)

        let observer = CancellationJournalObserver()
        fixture.pool.add(transactionObserver: observer)
        let engine = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            copyEngine: CopyEngine(chunkSize: chunk, canRenameExclusively: { _ in false })
        )
        var cancelled = false
        let warning = SDImportError.partialCopyMayRemain(output)
        #expect(throws: warning) {
            _ = try engine.importFiles(jobID: jobID, requiresReviewedDestinations: true, shouldCancel: {
                if cancelled { return true }
                switch restriction {
                case .unreadableOutput:
                    let size = try? fm.attributesOfItem(atPath: output.path)[.size] as? NSNumber
                    cancelled = size?.intValue == chunk
                case .cannotCreateRecoveryFolder:
                    cancelled = (try? fixture.jobRepository.copyAttempts(jobID: jobID).first?.staged) != nil
                }
                return cancelled
            })
        }
        #expect(cancelled)
        #expect(warning.localizedDescription.contains(output.path))
        #expect(try Data(contentsOf: source) == original)
        let expectedSize = restriction == .unreadableOutput ? chunk : original.count
        #expect(observer.visibleBytesAtRollbackCommit == expectedSize)
        let size = try fm.attributesOfItem(atPath: output.path)[.size] as? NSNumber
        #expect(size?.intValue == expectedSize)

        // History's Original Report is available as soon as the import returns.
        let job = try #require(try fixture.jobRepository.fetchJob(id: jobID))
        let json = URL(fileURLWithPath: try #require(job.summaryJSONPath))
        let markdown = URL(fileURLWithPath: try #require(job.summaryMarkdownPath))
        let reportedFile = try #require(ImportReportLoader().loadJSON(from: json).files.first)
        #expect(reportedFile.copyStatus == .failed)
        #expect(reportedFile.error == warning.localizedDescription)
        let text = try String(contentsOf: markdown, encoding: .utf8)
        #expect(text.contains("- failed: `1`"))
        #expect(text.contains(warning.localizedDescription))

        let recovery = RecoveryService(jobRepository: fixture.jobRepository)
        _ = try recovery.recoverInterruptedImports()
        #expect(try recovery.recoverInterruptedImports().recoveredJobs == 0)
        let stored = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        #expect(stored.copyStatus == .failed)
        #expect(stored.error == warning.localizedDescription)
        #expect(try fixture.jobRepository.fetchJob(id: jobID)?.status == .failed)
        #expect(try fixture.jobRepository.needsDestinationReview(jobID: jobID))
        #expect(try fixture.jobRepository.isUnverifiedDestination(output))
        let fingerprint = FileFingerprint.compute(
            size: file.size, modificationDateString: file.modificationDateString,
            identityHint: file.relativePath ?? file.filename
        )
        #expect(try !fixture.dedupeRepository.contains(fingerprint))
        let rescan = try fixture.scanner.scan(fixture.scanRequest(jobID: "rescan-cancel-permission"))
        #expect(rescan.knownFiles == 0)
    }

    @Test("a live cancellation explains a report write failure and retries both reports after restart")
    func retriesCancelledReportsAfterWriteFailure() throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture.rootURL) }
        let source = fixture.mountURL.appendingPathComponent("RETAIN.MOV")
        let bytes = Data(repeating: 3, count: 128_000)
        try fixture.writeFile(source, bytes: bytes)
        let jobID = "cancel-with-read-only-reports"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let file = try #require(try fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        let output = URL(fileURLWithPath: try #require(file.plannedDestinationPath))
        let parent = output.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try setDeniedAccess("add_subdirectory", under: parent)
        let engine = ImportEngine(jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
                                  copyEngine: CopyEngine(canRenameExclusively: { _ in false }))
        let warning = SDImportError.partialCopyMayRemain(output)
        let job = try #require(try fixture.jobRepository.fetchJob(id: jobID))
        let json = URL(fileURLWithPath: try #require(job.summaryJSONPath))
        let markdown = URL(fileURLWithPath: try #require(job.summaryMarkdownPath))
        let originalMarkdown = try Data(contentsOf: markdown)

        try #require(chmod(fixture.reportsURL.path, 0o500) == 0)
        defer { _ = chmod(fixture.reportsURL.path, 0o700) }
        let failure = try #require(throws: SDImportError.self) {
            try engine.importFiles(jobID: jobID, shouldCancel: {
                (try? fixture.jobRepository.copyAttempts(jobID: jobID).first?.staged) != nil
            })
        }
        guard case .cleanupReportsPending(let retained, let reason) = failure else {
            Issue.record("Expected a pending report update, got \(failure)")
            return
        }
        let cause = try #require(throws: CocoaError.self) {
            try ReportWriter().rewriteReports(jobID: jobID, jobRepository: fixture.jobRepository)
        }
        #expect(cause.code == .fileWriteNoPermission)
        #expect(reason == cause.localizedDescription)
        #expect(retained == warning)
        #expect(failure.localizedDescription.contains(warning.localizedDescription))
        #expect(failure.localizedDescription.contains(reason))
        #expect(failure.isCopyCleanupWarning)
        #expect(try fixture.jobRepository.fetchJob(id: jobID)?.failedFiles == 1)
        #expect(try fixture.jobRepository.fetchJobFiles(jobID: jobID).first?.error == warning.localizedDescription)
        #expect(try fixture.jobRepository.copyAttempts(jobID: jobID).isEmpty)
        #expect(try ImportReportLoader().loadJSON(from: json).files.first?.copyStatus == .pending)
        #expect(try Data(contentsOf: markdown) == originalMarkdown)

        let restarted = JobRepository(pool: try DatabasePool(path: fixture.pool.path))
        let recovery = RecoveryService(jobRepository: restarted)
        _ = try recovery.recoverInterruptedImports()
        #expect(try restarted.interruptedImportJobs().map(\.id) == [jobID])
        try #require(chmod(fixture.reportsURL.path, 0o700) == 0)
        _ = try recovery.recoverInterruptedImports()
        #expect(try restarted.interruptedImportJobs().isEmpty)
        #expect(try ImportReportLoader().loadJSON(from: json).files.first?.error == warning.localizedDescription)
        #expect(try String(contentsOf: markdown, encoding: .utf8).contains(warning.localizedDescription))
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try Data(contentsOf: output) == bytes)
    }

    @Test("cancelling after the first reservation update fails removes only the untouched empty output",
          arguments: OutputChange.allCases)
    func cancelsDirectCopyAfterReservationFailure(_ change: OutputChange) throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture.rootURL) }
        let source = fixture.mountURL.appendingPathComponent("CLIP.MOV")
        let original = Data("original movie".utf8)
        try fixture.writeFile(source, bytes: original)
        let jobID = "cancel-during-reservation"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let file = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        let output = URL(fileURLWithPath: try #require(file.plannedDestinationPath))
        try fixture.pool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_reservation BEFORE UPDATE OF attempt_json ON import_copy_attempts
                WHEN json_type(CAST(NEW.attempt_json AS TEXT), '$.reservedDestination') IS NOT NULL
                  AND json_type(CAST(NEW.attempt_json AS TEXT), '$.rollbackRequested') IS NULL
                BEGIN SELECT RAISE(ABORT, 'reservation failed'); END
                """)
        }
        let engine = ImportEngine(jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
                                  copyEngine: CopyEngine(canRenameExclusively: { _ in false }))
        let edited = Data("external edit".utf8)
        var cancelled = false
        let expected: SDImportError = change == .unchanged ? .cancelled : .partialCopyMayRemain(output)
        #expect(throws: expected) {
            try engine.importFiles(jobID: jobID, shouldCancel: {
                if cancelled { return true }
                guard fm.fileExists(atPath: output.path) else { return false }
                do {
                    #expect(try Data(contentsOf: output).isEmpty)
                    let attempt = try #require(fixture.jobRepository.copyAttempts(jobID: jobID).first)
                    #expect(attempt.directCopyDigest != nil)
                    #expect(attempt.reservedDestination == nil)
                    switch change {
                    case .unchanged:
                        break
                    case .editedInPlace:
                        let handle = try FileHandle(forWritingTo: output)
                        defer { try? handle.close() }
                        try handle.write(contentsOf: edited)
                    case .replaced:
                        // Identical empty content, different file.
                        try Data().write(to: output, options: .atomic)
                    }
                } catch { Issue.record("Could not inspect or alter the reservation: \(error)") }
                cancelled = true
                return true
            })
        }
        #expect(cancelled)
        #expect(try Data(contentsOf: source) == original)
        #expect(try !fixture.jobRepository.hasUnresolvedCopies(jobID: jobID))
        let fingerprint = FileFingerprint.compute(size: file.size, modificationDateString: file.modificationDateString,
                                                  identityHint: file.relativePath ?? file.filename)
        #expect(try !fixture.dedupeRepository.contains(fingerprint))
        let stored = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        #expect(try fixture.jobRepository.isUnverifiedDestination(output) == (change != .unchanged))
        if change == .unchanged {
            #expect(!fm.fileExists(atPath: output.path))
            #expect(stored.copyStatus == .pending)
            #expect(try fixture.jobRepository.fetchJob(id: jobID)?.status == .cancelled)
            try fixture.pool.write { try $0.execute(sql: "DROP TRIGGER fail_reservation") }
            #expect(try engine.importFiles(jobID: jobID).importedFiles == 1)
            #expect(try Data(contentsOf: output) == original)
        } else {
            #expect(try Data(contentsOf: output) == (change == .editedInPlace ? edited : Data()))
            #expect(stored.copyStatus == .failed)
            #expect(stored.error == expected.localizedDescription)
        }
    }

    @Test("cancellation during a failing write reconciles every byte written under the final name",
          arguments: [false, true])
    func cancelsDirectCopyDuringWriteError(replaceOutput: Bool) throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture.rootURL) }
        let chunk = 64 * 1024
        let source = fixture.mountURL.appendingPathComponent("CLIP.MOV")
        let original = Data(repeating: 1, count: 3 * chunk)
        let replacement = Data("other file".utf8)
        try fixture.writeFile(source, bytes: original)
        let jobID = "cancel-during-write-error"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let row = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        let output = URL(fileURLWithPath: try #require(row.plannedDestinationPath))
        var writes = 0
        var cancelled = false
        let copy = CopyEngine(chunkSize: chunk, canRenameExclusively: { _ in false }, writeBytes: { fd, buffer, count in
            writes += 1
            if writes == 1 { return Darwin.write(fd, buffer, count) }
            if writes == 2 { return Darwin.write(fd, buffer, 17) }
            if replaceOutput {
                do { try replacement.write(to: output, options: .atomic) }
                catch { Issue.record("Could not replace the output: \(error)") }
            }
            // The transfer has received Cancel. The pending write returns an error before the loop can poll.
            cancelled = true
            errno = EIO
            return -1
        })
        let engine = ImportEngine(jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository, copyEngine: copy)
        let expected: SDImportError = replaceOutput ? .partialCopyMayRemain(output) : .cancelled
        #expect(throws: expected) {
            try engine.importFiles(jobID: jobID, shouldCancel: { cancelled })
        }
        #expect(writes == 3)
        #expect(try Data(contentsOf: source) == original)
        #expect(try !fixture.jobRepository.hasUnresolvedCopies(jobID: jobID))
        #expect(try RecoveryService(jobRepository: fixture.jobRepository).recoverInterruptedImports().recoveredJobs == 0)
        let stored = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        if replaceOutput {
            #expect(try Data(contentsOf: output) == replacement)
            #expect(stored.copyStatus == .failed)
            #expect(stored.error == expected.localizedDescription)
            #expect(try fixture.jobRepository.isUnverifiedDestination(output))
        } else {
            #expect(!fm.fileExists(atPath: output.path))
            #expect(stored.copyStatus == .pending)
            #expect(try fixture.jobRepository.fetchJob(id: jobID)?.status == .cancelled)
        }
    }

    @Test("cleanup uses the pinned directory to report and quarantine a retained file after a rename")
    func reportsRetainedCopyInRenamedFolder() throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture.rootURL) }
        let source = fixture.mountURL.appendingPathComponent("CLIP.MOV")
        let original = Data(repeating: 1, count: 3 * 64 * 1024)
        try fixture.writeFile(source, bytes: original)
        let jobID = "cancel-in-renamed-folder"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let row = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        let output = URL(fileURLWithPath: try #require(row.plannedDestinationPath))
        let folder = output.deletingLastPathComponent()
        let moved = folder.deletingLastPathComponent().appendingPathComponent("Moved")
        let retained = moved.appendingPathComponent(output.lastPathComponent)
        let engine = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            copyEngine: CopyEngine(chunkSize: 64 * 1024, canRenameExclusively: { _ in false })
        )
        var renamed = false
        let warning = try #require(throws: SDImportError.self) {
            try engine.importFiles(jobID: jobID, shouldCancel: {
                if renamed { return true }
                guard (try? fixture.jobRepository.copyAttempts(jobID: jobID).first?.staged) != nil else { return false }
                do {
                    try fm.moveItem(at: folder, to: moved)
                    // Keep the file under its public name by denying the read needed for safe deletion.
                    try fm.setAttributes([.posixPermissions: 0o200], ofItemAtPath: retained.path)
                    renamed = true
                } catch { Issue.record("Could not prepare the renamed output: \(error)") }
                return renamed
            })
        }
        #expect(renamed)
        guard case .partialCopyMayRemain(let reported) = warning else {
            Issue.record("Expected the retained-file warning, received \(warning)")
            return
        }
        #expect(reported.lastPathComponent == retained.lastPathComponent)
        #expect(ImportCopyDirectoryIdentity(at: moved)?.matches(at: reported.deletingLastPathComponent()) == true)
        #expect(!fm.fileExists(atPath: output.path))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: retained.path)
        #expect(try Data(contentsOf: retained) == original)
        let stored = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        #expect(stored.copyStatus == .failed)
        #expect(stored.error == warning.localizedDescription)
        #expect(try fixture.jobRepository.isUnverifiedDestination(retained))
    }

    @Test("cancellation observed after a verification read fails preserves the file with a warning")
    func cancelsAfterVerificationReadError() throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture.rootURL) }
        let source = fixture.mountURL.appendingPathComponent("CLIP.MOV")
        try fixture.writeFile(source, bytes: Data("movie".utf8))
        let jobID = "cancel-on-verification-error"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let row = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        let output = URL(fileURLWithPath: try #require(row.plannedDestinationPath))
        let warning = SDImportError.partialCopyMayRemain(output)
        let engine = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            copyEngine: CopyEngine(canRenameExclusively: { _ in false })
        )
        var verificationStarted = false
        #expect(throws: warning) {
            try engine.importFiles(jobID: jobID, shouldCancel: {
                if verificationStarted { return true }
                if (try? fixture.jobRepository.copyAttempts(jobID: jobID).first?.staged) != nil {
                    do {
                        try fm.setAttributes([.posixPermissions: 0o200], ofItemAtPath: output.path)
                        verificationStarted = true
                    } catch { Issue.record("Could not make this output unreadable: \(error)") }
                }
                return false
            })
        }
        let stored = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        #expect(stored.copyStatus == .failed)
        #expect(stored.error == warning.localizedDescription)
        #expect(try !fixture.jobRepository.hasUnresolvedCopies(jobID: jobID))
    }

    private func checkDirectCopyCancellation(reviewedFolders: Bool, duringVerification: Bool, change: OutputChange) throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        let completed = fixture.mountURL.appendingPathComponent("A.MOV")
        let source = fixture.mountURL.appendingPathComponent("B.MOV")
        let completedBytes = Data("completed movie".utf8)
        let chunkSize = 64 * 1024
        let original = Data(repeating: 1, count: 2 * chunkSize)
        let edited = Data(repeating: 2, count: duringVerification ? original.count : chunkSize)
        try fixture.writeFile(completed, bytes: completedBytes)
        try fixture.writeFile(source, bytes: original)
        let summary = try fixture.scanner.scan(fixture.scanRequest(jobID: "direct-copy-cancelled"))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: summary.jobID)
        let completedPath = try #require(files.first { $0.filename == completed.lastPathComponent }?.plannedDestinationPath)
        let finalPath = try #require(files.first { $0.filename == source.lastPathComponent }?.plannedDestinationPath)
        let finalURL = URL(fileURLWithPath: finalPath)
        let plans = ImportPlanBuilder.plansForStoredImport(files: files)
        let approval = reviewedFolders ? ReviewedImportDestinations(plans: plans) : nil
        try #require(!reviewedFolders || approval != nil)
        let engine = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            copyEngine: CopyEngine(chunkSize: chunkSize, canRenameExclusively: { _ in false }),
            reviewedDestinations: approval
        )
        var verificationChecks = 0
        var cancelled = false
        let expectedError = change == .unchanged ? SDImportError.cancelled : .partialCopyMayRemain(finalURL)
        #expect(throws: expectedError) {
            _ = try engine.importFiles(jobID: summary.jobID, requiresReviewedDestinations: true, shouldCancel: {
                if cancelled { return true }
                guard fm.fileExists(atPath: finalPath) else { return false }
                if duringVerification {
                    guard let attempts = try? fixture.jobRepository.copyAttempts(jobID: summary.jobID),
                          attempts.first?.staged != nil else { return false }
                    verificationChecks += 1
                    // First check is before verification. The second is during the digest.
                    guard verificationChecks > 1 else { return false }
                } else {
                    // Cancel after the first chunk while the final-name output is still truncated.
                    guard let attrs = try? fm.attributesOfItem(atPath: finalPath),
                          (attrs[.size] as? NSNumber)?.intValue == chunkSize else { return false }
                }
                do {
                    switch change {
                    case .unchanged:
                        break
                    case .editedInPlace:
                        let handle = try FileHandle(forWritingTo: finalURL)
                        defer { try? handle.close() }
                        try handle.write(contentsOf: edited)
                    case .replaced:
                        try edited.write(to: finalURL, options: .atomic)
                    }
                } catch {
                    Issue.record("Could not alter the reserved output: \(error)")
                }
                cancelled = true
                return true
            })
        }
        #expect(cancelled)
        #expect(try !fixture.jobRepository.hasUnresolvedCopies(jobID: summary.jobID))
        #expect(try fixture.jobRepository.fetchJob(id: summary.jobID)?.status == (change == .unchanged ? .cancelled : .failed))
        #expect(try RecoveryService(jobRepository: fixture.jobRepository).recoverInterruptedImports().recoveredJobs == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: completedPath)) == completedBytes)
        #expect(try Data(contentsOf: source) == original)
        if change == .unchanged {
            #expect(!fm.fileExists(atPath: finalPath))
            let retry = try engine.importFiles(jobID: summary.jobID, requiresReviewedDestinations: true)
            #expect(retry.importedFiles == 1)
            #expect(try Data(contentsOf: finalURL) == original)
        } else {
            #expect(try Data(contentsOf: finalURL) == edited)
            #expect(try fixture.jobRepository.isUnverifiedDestination(finalURL))
        }
    }

    @Test("an unreviewed import can retry after losing a staging file")
    func unreviewedStagingFailureRemainsRetryable() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_0001.JPG")
        try fixture.writeFile(source, bytes: Data("sample".utf8))
        let jobID = "unreviewed-retry"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        let destination = try #require(files.first?.destinationDirectory)
        var removedStage = false
        let result = try fixture.importEngine.importFiles(jobID: jobID, onProgress: { progress in
            guard !removedStage, progress.copiedBytes > 0,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: destination),
                  let stage = names.first(where: { $0.hasPrefix(".sdimport-") && $0.hasSuffix(".part") })
            else { return }
            let path = URL(fileURLWithPath: destination).appendingPathComponent(stage)
            do {
                try FileManager.default.removeItem(at: path)
                removedStage = true
            } catch {
                Issue.record("The staging fixture could not be removed: \(error)")
            }
        })
        #expect(removedStage)
        #expect(result.failedFiles == 1)
        #expect(try !fixture.jobRepository.needsDestinationReview(jobID: jobID))
        #expect(try fixture.importEngine.importFiles(jobID: jobID).importedFiles == 1)
    }

    @Test("scan import and rescan marks the same source as known")
    func scanImportAndRescanUsesDedupe() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_0001.JPG")
        try fixture.writeFile(source, bytes: Data("sample-image-bytes".utf8))

        let summary1 = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-1")
        )

        #expect(summary1.scannedFiles == 1)
        #expect(summary1.newFiles == 1)
        #expect(summary1.knownFiles == 0)

        let result = try fixture.importEngine.importFiles(jobID: "job-1")

        #expect(result.importedFiles == 1)
        #expect(result.failedFiles == 0)
        #expect(
            FileManager.default.fileExists(
                atPath: fixture.photosURL
                    .appendingPathComponent("2024-07-15 TEST", isDirectory: true)
                    .appendingPathComponent("IMG_0001.JPG")
                    .path
            )
        )

        let summary2 = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-2")
        )

        #expect(summary2.newFiles == 0)
        #expect(summary2.knownFiles == 1)
    }

    @Test("scan and persisted history count an Insta360 recording once")
    func scanCountsInsta360RecordingOnce() throws {
        let fixture = try Fixture()
        let directory = fixture.mountURL.appendingPathComponent("DCIM/Camera01", isDirectory: true)
        for filename in [
            "VID_20181001_210458_00_007.insv",
            "VID_20181001_210458_10_007.insv",
            "LRV_20181001_210458_01_007.lrv",
            "LRV_20181001_210458_11_007.lrv"
        ] {
            try fixture.writeFile(
                directory.appendingPathComponent(filename),
                bytes: Data(filename.utf8)
            )
        }

        let summary = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-insta360-count")
        )
        let maybeJob = try fixture.jobRepository.fetchJob(id: "job-insta360-count")
        let job = try #require(maybeJob)

        #expect(summary.scannedFiles == 1)
        #expect(summary.newFiles == 1)
        #expect(summary.knownFiles == 0)
        #expect(summary.unsupportedFiles == 0)
        #expect(job.scannedFiles == 1)
        #expect(job.newFiles == 1)
        #expect(job.unsupportedFiles == 0)

        let scannedFiles = try fixture.jobRepository.fetchJobFiles(jobID: "job-insta360-count")
        let builder = ImportPlanBuilder(
            sessions: [
                ImportPlanSession(
                    date: "2024-07-15",
                    label: "TEST",
                    photoCount: 0,
                    videoCount: 1,
                    unsupportedCount: 0,
                    includePhotos: false,
                    includeVideos: true,
                    includeSidecars: false
                )
            ],
            organizationPreset: .classicDatedFolders,
            roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL),
            fallbackLocation: "TEST",
            volumeName: "CARD"
        )
        try fixture.jobRepository.updateJobImportPlan(
            jobID: "job-insta360-count",
            destinationRoots: nil,
            updates: builder.updates(files: scannedFiles)
        )
        let maybePlannedJob = try fixture.jobRepository.fetchJob(id: "job-insta360-count")
        let plannedJob = try #require(maybePlannedJob)
        #expect(plannedJob.newFiles == 1)
        #expect(plannedJob.unsupportedFiles == 0)

        var finalProgress: ImportProgress?
        let result = try fixture.importEngine.importFiles(
            jobID: "job-insta360-count",
            onProgress: { finalProgress = $0 }
        )
        #expect(result.importedFiles == 1)
        #expect(result.skippedFiles == 0)
        #expect(result.failedFiles == 0)
        #expect(finalProgress?.totalFiles == 1)
        #expect(finalProgress?.doneFiles == 1)
        #expect(finalProgress?.importedFiles == 1)
        #expect(finalProgress?.recentFiles.count == 1)
        #expect(finalProgress?.recentFiles.first?.filename == "Insta360")
        #expect(finalProgress?.recentFiles.first?.memberCount == 4)
        let maybeImportedJob = try fixture.jobRepository.fetchJob(id: "job-insta360-count")
        let importedJob = try #require(maybeImportedJob)
        #expect(importedJob.newFiles == 1)
        #expect(importedJob.unsupportedFiles == 0)
        #expect(importedJob.importedFiles == 1)
        #expect(importedJob.skippedFiles == 0)
        #expect(importedJob.failedFiles == 0)

        let importedFiles = try fixture.jobRepository.fetchJobFiles(jobID: "job-insta360-count")
        let receiptTotals = ImportReceiptTotals(files: importedFiles)
        #expect(receiptTotals.copiedFiles == 1)
        #expect(receiptTotals.copiedBytes == importedFiles.reduce(Int64(0)) { $0 + $1.size })

        let reportURL = fixture.reportsURL
            .appendingPathComponent("job-insta360-count")
            .appendingPathExtension("json")
        let report = try ImportReportLoader().loadJSON(from: reportURL)
        #expect(report.summary.scannedFiles == 1)
        #expect(report.summary.newFiles == 1)
        #expect(report.summary.unsupportedFiles == 0)
        let markdown = try String(
            contentsOf: fixture.reportsURL
                .appendingPathComponent("job-insta360-count")
                .appendingPathExtension("md"),
            encoding: .utf8
        )
        #expect(markdown.contains("- copied: `1`"))
        #expect(markdown.components(separatedBy: "- Insta360 recording (Copied").count - 1 == 1)
    }

    @Test("orphan Insta360 proxies stay unsupported when present in local history")
    func localHistoryDoesNotMakeOrphanInsta360ProxyKnown() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent(
            "DCIM/Camera01/LRV_20181001_210458_01_007.lrv"
        )
        try fixture.writeFile(source, bytes: Data("orphan-proxy".utf8))

        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: "job-orphan-baseline"))
        let baseline = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-orphan-baseline").first
        )
        let fingerprint = FileFingerprint(
            size: baseline.size,
            modificationDate: Date(
                timeIntervalSince1970: TimeInterval(try #require(baseline.modificationTimeEpochSeconds))
            ),
            modificationDateString: baseline.modificationDateString,
            identityHint: baseline.relativePath,
            value: try #require(baseline.fingerprint)
        )
        try fixture.dedupeRepository.recordImported(
            fingerprint,
            jobID: "previous-import",
            sourcePath: source.path
        )

        let summary = try fixture.scanner.scan(
            ScanRequest(
                mountURL: fixture.mountURL,
                volumeName: "CARD",
                location: "TEST",
                roots: DestinationRoots(
                    photosURL: fixture.photosURL,
                    videosURL: fixture.videosURL
                ),
                reportsDirectoryURL: fixture.reportsURL,
                jobID: "job-orphan-local-history",
                portableReceiptsEnabled: true
            )
        )
        let scanned = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-orphan-local-history").first
        )
        let identity = PortableFileIdentity(
            size: scanned.size,
            modificationTimeEpochSeconds: try #require(scanned.modificationTimeEpochSeconds),
            relativePath: try #require(scanned.relativePath)
        )
        let portableSnapshot = try PortableImportReceiptLedger(
            sourceRootURL: fixture.mountURL
        ).load()

        #expect(summary.knownFiles == 0)
        #expect(summary.portableKnownFiles == 0)
        #expect(summary.unsupportedFiles == 1)
        #expect(scanned.decision == .unsupported)
        #expect(scanned.knownSource == nil)
        #expect(scanned.plannedDestinationPath == nil)
        #expect(scanned.copyStatus == .skipped)
        #expect(
            portableSnapshot.fingerprints.contains(
                PortableImportReceiptLedger.portableFingerprint(for: identity)
            ) == false
        )
    }

    @Test("malformed Insta360 proxies stay unsupported when present in portable history")
    func portableHistoryDoesNotMakeMalformedInsta360ProxyKnown() throws {
        let fixture = try Fixture()
        let bytes = Data("malformed-proxy".utf8)
        let relativePath = "DCIM/Camera01/preview.lrv"
        let source = fixture.mountURL.appendingPathComponent(relativePath)
        try fixture.writeFile(source, bytes: bytes)
        let identity = PortableFileIdentity(
            size: Int64(bytes.count),
            modificationTimeEpochSeconds: 1_700_000_000,
            relativePath: relativePath
        )
        try PortableImportReceiptLedger(sourceRootURL: fixture.mountURL).append(identity: identity)

        let summary = try fixture.scanner.scan(
            ScanRequest(
                mountURL: fixture.mountURL,
                volumeName: "CARD",
                location: "TEST",
                roots: DestinationRoots(
                    photosURL: fixture.photosURL,
                    videosURL: fixture.videosURL
                ),
                reportsDirectoryURL: fixture.reportsURL,
                jobID: "job-malformed-portable-history",
                portableReceiptsEnabled: true
            )
        )
        let scanned = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-malformed-portable-history")
                .first(where: { $0.filename == "preview.lrv" })
        )

        #expect(summary.knownFiles == 0)
        #expect(summary.portableKnownFiles == 0)
        #expect(summary.unsupportedFiles == 1)
        #expect(scanned.decision == .unsupported)
        #expect(scanned.knownSource == nil)
        #expect(scanned.plannedDestinationPath == nil)
        #expect(scanned.copyStatus == .skipped)
    }

    @Test("partial-known Insta360 recording stays one recording after import")
    func partialKnownInsta360RecordingStaysAggregated() throws {
        let fixture = try Fixture()
        let masterNames = [
            "VID_20181001_210458_00_009.insv",
            "VID_20181001_210458_10_009.insv"
        ]
        for masterName in masterNames {
            let master = fixture.mountURL.appendingPathComponent("DCIM/Camera01/\(masterName)")
            try fixture.writeFile(master, bytes: Data(masterName.utf8))
        }

        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: "job-insta360-master"))
        _ = try fixture.importEngine.importFiles(jobID: "job-insta360-master")

        let proxyNames = [
            "LRV_20181001_210458_01_009.lrv",
            "LRV_20181001_210458_11_009.lrv"
        ]
        for proxyName in proxyNames {
            let proxy = fixture.mountURL.appendingPathComponent("DCIM/Camera01/\(proxyName)")
            try fixture.writeFile(proxy, bytes: Data(proxyName.utf8))
        }
        let summary = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-insta360-partial")
        )
        #expect(summary.newFiles == 1)
        #expect(summary.knownFiles == 0)
        #expect(summary.unsupportedFiles == 0)

        let files = try fixture.jobRepository.fetchJobFiles(jobID: "job-insta360-partial")
        let builder = ImportPlanBuilder(
            sessions: [
                ImportPlanSession(
                    date: "2024-07-15",
                    label: "TEST",
                    photoCount: 0,
                    videoCount: 1,
                    unsupportedCount: 0,
                    includePhotos: false,
                    includeVideos: true,
                    includeSidecars: false
                )
            ],
            organizationPreset: .classicDatedFolders,
            roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL),
            fallbackLocation: "TEST",
            volumeName: "CARD"
        )
        try fixture.jobRepository.updateJobImportPlan(
            jobID: "job-insta360-partial",
            destinationRoots: nil,
            updates: builder.updates(files: files)
        )
        var finalProgress: ImportProgress?
        let result = try fixture.importEngine.importFiles(
            jobID: "job-insta360-partial",
            onProgress: { finalProgress = $0 }
        )
        #expect(result.importedFiles == 1)
        #expect(result.skippedFiles == 0)
        #expect(finalProgress?.totalFiles == 1)
        #expect(finalProgress?.doneFiles == 1)
        #expect(finalProgress?.importedFiles == 1)

        let maybeJob = try fixture.jobRepository.fetchJob(id: "job-insta360-partial")
        let job = try #require(maybeJob)
        #expect(job.newFiles == 1)
        #expect(job.knownFiles == 0)
        #expect(job.unsupportedFiles == 0)
        #expect(job.importedFiles == 1)
        #expect(job.skippedFiles == 0)
        #expect(job.failedFiles == 0)
    }

    enum Insta360RescanScenario: CaseIterable {
        case originalFolder
        case differentFolder
        case originalCopyMissing
        case originalCopyChangedAfterReview
        case missingSourceLens
        case remountedWithDifferentFolderScope
        case differentVolumeAtNewPath
        case cancelledAgainBeforeCopy
        case recoveredMissingSourceLens
        case wrongExistingLens
        case verifiedExistingLens
    }

    @Test("rescan keeps both Insta360 lens files together", arguments: Insta360RescanScenario.allCases)
    func rescanKeepsInsta360LensFilesTogether(scenario: Insta360RescanScenario) throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("DCIM/Camera01", isDirectory: true)
        let names = ["VID_20181001_210458_00_009.insv", "VID_20181001_210458_10_009.insv"]
        for name in names {
            try fixture.writeFile(source.appendingPathComponent(name), bytes: Data(name.utf8))
        }

        let defaultRoots = DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL)
        let previousJob = "interrupted"
        let uuid = "original-card"
        let previousRequest = ScanRequest(
            mountURL: fixture.mountURL, volumeName: "CARD", volumeUUID: uuid,
            location: "TEST", roots: defaultRoots, jobID: previousJob,
            portableReceiptsEnabled: true, volumeMountPath: fixture.mountURL.path
        )
        _ = try fixture.scanner.scan(previousRequest)
        let previousFiles = try fixture.jobRepository.fetchJobFiles(jobID: previousJob)
        let customRoot = fixture.videosURL.appendingPathComponent("Custom destination", isDirectory: true)
        let previousPlan = ImportPlanBuilder(
            sessions: [],
            organizationPreset: .classicDatedFolders,
            roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: customRoot),
            fallbackLocation: "Custom name",
            volumeName: "CARD"
        )
        let firstPlans = previousPlan.plans(files: previousFiles)
        try fixture.jobRepository.updateJobImportPlan(
            jobID: previousJob, destinationRoots: previousPlan.roots, updates: firstPlans.compactMap(\.update)
        )
        let initialPaths = firstPlans.compactMap(\.destinationPath)
        let previousEngine = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            portableReceiptsEnabled: true
        )
        #expect(throws: SDImportError.cancelled) {
            try previousEngine.importFiles(
                jobID: previousJob, requiresReviewedDestinations: true,
                shouldCancel: { initialPaths.contains(where: FileManager.default.fileExists(atPath:)) }
            )
        }
        try RecoveryService(jobRepository: fixture.jobRepository, portableReceiptsEnabled: true)
            .recoverInterruptedImport(jobID: previousJob)
        let interrupted = try fixture.jobRepository.fetchJobFiles(jobID: previousJob)
        let copied = try #require(interrupted.first { $0.copyStatus == .copied })
        let uncopied = try #require(interrupted.first { $0.copyStatus != .copied })
        let originalPath = try #require(copied.finalDestinationPath)
        let originalFolder = URL(fileURLWithPath: originalPath).deletingLastPathComponent()
        #expect(Set(initialPaths.filter { FileManager.default.fileExists(atPath: $0) }) == [originalPath])
        if scenario == .originalCopyMissing {
            try FileManager.default.removeItem(atPath: originalPath)
        }
        if scenario == .missingSourceLens || scenario == .recoveredMissingSourceLens {
            try FileManager.default.removeItem(atPath: uncopied.sourcePath)
        }
        if scenario == .wrongExistingLens || scenario == .verifiedExistingLens {
            let path = try #require(uncopied.plannedDestinationPath)
            let bytes = scenario == .wrongExistingLens
                ? Data(repeating: 0, count: Int(uncopied.size)) : Data(uncopied.filename.utf8)
            try fixture.writeFile(URL(fileURLWithPath: path), bytes: bytes)
        }
        var mount = fixture.mountURL
        if scenario == .remountedWithDifferentFolderScope || scenario == .differentVolumeAtNewPath {
            mount = fixture.rootURL.appendingPathComponent("CARD 1", isDirectory: true)
            try FileManager.default.moveItem(at: fixture.mountURL, to: mount)
        }
        let selectedFolder = scenario == .remountedWithDifferentFolderScope
            ? mount.appendingPathComponent("DCIM", isDirectory: true) : mount

        func rescan(_ jobID: String, recovering previous: String) throws -> ([JobFileRecord], Insta360RescanRecovery) {
            let request = ScanRequest(
                mountURL: selectedFolder, volumeName: "CARD",
                volumeUUID: scenario == .differentVolumeAtNewPath ? "replacement-card" : uuid,
                location: "TEST", roots: defaultRoots, jobID: jobID,
                portableReceiptsEnabled: true, volumeMountPath: mount.path, rescanOfJobID: previous
            )
            let folders = try Insta360RescanRecovery.prepare(
                request: request, jobRepository: fixture.jobRepository
            ).destinationFolders
            #expect(folders == (scenario == .differentVolumeAtNewPath ? [] : [originalFolder.resolvingSymlinksInPath()]))
            _ = try fixture.scanner.scan(request)
            let files = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
            let recovery = try Insta360RescanRecovery(
                request: request, scannedFiles: files, jobRepository: fixture.jobRepository
            )
            #expect(try fixture.jobRepository.fetchJob(id: jobID)?.rescanOfJobID == previous)
            return (files, recovery)
        }

        func builder(_ recovery: Insta360RescanRecovery, preferOriginal: Bool = true) -> ImportPlanBuilder {
            ImportPlanBuilder(
                sessions: [], organizationPreset: .classicDatedFolders, roots: defaultRoots,
                fallbackLocation: "TEST", volumeName: "CARD",
                insta360Recovery: recovery, useOriginalInsta360Folders: preferOriginal
            )
        }

        func engine(for plans: [ImportFilePlan]) -> ImportEngine {
            ImportEngine(
                jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
                portableReceiptsEnabled: true,
                reviewedInsta360RescanMembers: Set(plans.filter(\.isInsta360RescanMember).compactMap { $0.update?.id })
            )
        }

        var newJob = "fresh-review"
        var (scanned, recovery) = try rescan(newJob, recovering: previousJob)
        if scenario == .missingSourceLens {
            #expect(recovery.hasIncompleteRecordings)
            #expect(builder(recovery).plans(files: scanned).map(\.disposition) == [.notReady])
            return
        }
        if scenario == .cancelledAgainBeforeCopy {
            let alternate = builder(recovery, preferOriginal: false).plans(files: scanned)
            #expect(alternate.filter(\.willCopy).count == 2)
            try fixture.jobRepository.updateJobImportPlan(
                jobID: newJob, destinationRoots: defaultRoots, updates: alternate.compactMap(\.update)
            )
            #expect(throws: SDImportError.cancelled) {
                try engine(for: alternate).importFiles(
                    jobID: newJob, requiresReviewedDestinations: true, shouldCancel: { true }
                )
            }
            #expect(try fixture.jobRepository.fetchJob(id: newJob)?.status == .cancelled)
            #expect(alternate.compactMap(\.destinationPath).allSatisfy { !FileManager.default.fileExists(atPath: $0) })
            (scanned, recovery) = try rescan("rescan-after-second-cancellation", recovering: newJob)
            newJob = "rescan-after-second-cancellation"
        }
        if scenario == .recoveredMissingSourceLens {
            #expect(builder(recovery).plans(files: scanned).map(\.disposition) == [.notReady])
            try fixture.writeFile(URL(fileURLWithPath: uncopied.sourcePath), bytes: Data(uncopied.filename.utf8))
            (scanned, recovery) = try rescan("rescan-after-restoring-lens", recovering: newJob)
            newJob = "rescan-after-restoring-lens"
        }
        if scenario == .wrongExistingLens {
            let conflicted = builder(recovery).plans(files: scanned)
            #expect(conflicted.filter { $0.disposition == .alreadyExists }.count == 1)
            #expect(conflicted.filter { $0.disposition.attention == .blocking }.count == 1)
            #expect(conflicted.allSatisfy { !$0.willCopy })
        }
        if scenario == .verifiedExistingLens {
            #expect(builder(recovery).plans(files: scanned).map(\.disposition) == [.alreadyExists, .alreadyExists])
            return
        }

        let usesOriginal = scenario != .differentFolder && scenario != .originalCopyMissing
            && scenario != .differentVolumeAtNewPath && scenario != .wrongExistingLens
        let freshPlan = builder(recovery, preferOriginal: usesOriginal)
        let planned = freshPlan.plans(files: scanned)
        let destinationPaths = planned.compactMap(\.destinationPath)
        let destinationFolders = Set(destinationPaths.map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().resolvingSymlinksInPath()
        })
        #expect(destinationPaths.count == 2)
        #expect(destinationFolders.count == 1)
        #expect(destinationFolders.contains(originalFolder.resolvingSymlinksInPath()) == usesOriginal)
        #expect(planned.filter(\.willCopy).count == (usesOriginal ? 1 : 2))
        try fixture.jobRepository.updateJobImportPlan(
            jobID: newJob, destinationRoots: freshPlan.roots, updates: planned.compactMap(\.update)
        )
        let engine = engine(for: planned)
        if scenario == .originalCopyChangedAfterReview {
            try fixture.writeFile(
                URL(fileURLWithPath: originalPath), bytes: Data(repeating: 0, count: Int(copied.size))
            )
            #expect(freshPlan.plans(files: scanned).contains { $0.disposition.attention == .blocking })
            #expect(throws: SDImportError.insta360RescanCopyChanged) {
                try engine.importFiles(jobID: newJob, requiresReviewedDestinations: true)
            }
            let existing = destinationPaths.filter { FileManager.default.fileExists(atPath: $0) }
                .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
            #expect(existing == [URL(fileURLWithPath: originalPath).resolvingSymlinksInPath()])
            return
        }

        let result = try engine.importFiles(jobID: newJob, requiresReviewedDestinations: true)
        #expect(result.importedFiles == 1)
        #expect(result.failedFiles == 0)
        for path in destinationPaths {
            let url = URL(fileURLWithPath: path)
            #expect(try Data(contentsOf: url) == Data(url.lastPathComponent.utf8))
        }
    }

    enum InterruptedRecordingCopy: CaseIterable {
        case directLens
        case repeatedLens
        case repeatedProxy
        case repeatedProxyFirst
    }

    @Test("rescans verify recording members published before the copy was committed", arguments: InterruptedRecordingCopy.allCases)
    func rescanFindsUncommittedInsta360Destination(scenario: InterruptedRecordingCopy) throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("DCIM/Camera01", isDirectory: true)
        let lensNames = ["VID_20181001_210458_00_009.insv", "VID_20181001_210458_10_009.insv"]
        let proxyFirst = scenario == .repeatedProxyFirst
        // Camera filenames sort the proxy first. Exercise the reverse order as well.
        let proxyName = proxyFirst ? "LRV_20181001_210458_01_009.lrv" : "ZZZ_20181001_210458_01_009.lrv"
        let includesProxy = proxyFirst || scenario == .repeatedProxy
        let names = includesProxy ? lensNames + [proxyName] : lensNames
        let interruptedName = includesProxy ? proxyName : lensNames[0]
        for name in names {
            try fixture.writeFile(source.appendingPathComponent(name), bytes: Data(name.utf8))
        }
        let volumeUUID = "original-card"
        let previousJobID = "interrupted-before-commit"
        let roots = DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL)
        let custom = fixture.videosURL.appendingPathComponent("Original destination", isDirectory: true)
        let originalRoots = DestinationRoots(photosURL: fixture.photosURL, videosURL: custom)
        _ = try fixture.scanner.scan(ScanRequest(
            mountURL: fixture.mountURL, volumeName: "CARD", volumeUUID: volumeUUID,
            location: "TEST", roots: originalRoots, jobID: previousJobID, volumeMountPath: fixture.mountURL.path
        ))
        let originalFiles = try fixture.jobRepository.fetchJobFiles(jobID: previousJobID)
        let originalPlan = ImportPlanBuilder(
            sessions: [], organizationPreset: .classicDatedFolders, roots: originalRoots,
            fallbackLocation: "TEST", volumeName: "CARD"
        ).plans(files: originalFiles)
        try fixture.jobRepository.updateJobImportPlan(
            jobID: previousJobID, destinationRoots: originalRoots, updates: originalPlan.compactMap(\.update)
        )
        try fixture.pool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_copy_commit BEFORE INSERT ON items
                WHEN NEW.first_source_path GLOB '*/\(interruptedName)'
                BEGIN SELECT RAISE(ABORT, 'injected commit failure'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try fixture.importEngine.importFiles(jobID: previousJobID, requiresReviewedDestinations: true)
        }
        try fixture.pool.write { db in
            try db.execute(sql: "DROP TRIGGER fail_copy_commit")
        }
        let attempt = try #require(fixture.jobRepository.copyAttempts(jobID: previousJobID).first)
        let folder = attempt.destination.deletingLastPathComponent().resolvingSymlinksInPath()
        #expect(attempt.destination.lastPathComponent == interruptedName)
        #expect(try Data(contentsOf: attempt.destination) == Data(interruptedName.utf8))
        let committed = try fixture.jobRepository.fetchJobFiles(jobID: previousJobID).filter { $0.copyStatus == .copied }
        #expect(committed.map(\.filename) == (scenario == .repeatedProxy ? lensNames : []))

        func rescanRequest(_ jobID: String, previous: String) -> ScanRequest {
            ScanRequest(
                mountURL: source, volumeName: "CARD", volumeUUID: volumeUUID, location: "TEST", roots: roots,
                jobID: jobID, volumeMountPath: fixture.mountURL.path, rescanOfJobID: previous
            )
        }
        let replay = RecoveryService(jobRepository: fixture.jobRepository)
        var rescanOfJobID = previousJobID
        if scenario != .directLens {
            let unavailable = custom.deletingLastPathComponent().appendingPathComponent("Temporarily unavailable")
            let manager = FileManager.default
            try manager.moveItem(at: custom, to: unavailable)
            try replay.recoverInterruptedImport(jobID: previousJobID)
            #expect(try fixture.jobRepository.copyAttempts(jobID: previousJobID).count == 1)
            let firstRescan = rescanRequest("cancelled-rescan", previous: previousJobID)
            _ = try fixture.scanner.scan(firstRescan)
            #expect(throws: SDImportError.cancelled) {
                try fixture.importEngine.importFiles(
                    jobID: firstRescan.jobID, requiresReviewedDestinations: true, shouldCancel: { true }
                )
            }
            try manager.moveItem(at: unavailable, to: custom)
            rescanOfJobID = firstRescan.jobID
        }

        let request = rescanRequest("fresh-review", previous: rescanOfJobID)
        let preparation = try Insta360RescanRecovery.prepare(request: request, jobRepository: fixture.jobRepository)
        #expect(preparation.destinationFolders == [folder])
        let otherSource = ScanRequest(
            mountURL: fixture.mountURL.appendingPathComponent("DCIM/Camera02", isDirectory: true),
            volumeName: "CARD", volumeUUID: volumeUUID, location: "TEST", roots: roots,
            jobID: "other-source", volumeMountPath: fixture.mountURL.path, rescanOfJobID: rescanOfJobID
        )
        let otherPreparation = try Insta360RescanRecovery.prepare(
            request: otherSource, jobRepository: fixture.jobRepository
        )
        #expect(otherPreparation.destinationFolders.isEmpty)
        if scenario != .directLens {
            try replay.recoverInterruptedImport(jobID: rescanOfJobID, preparation: otherPreparation)
            #expect(try fixture.jobRepository.copyAttempts(jobID: previousJobID).count == 1)
        }

        if scenario == .repeatedLens {
            let updatingOlderJob = try fixture.jobRepository.withImportLock(jobID: previousJobID) {
                try replay.recoverInterruptedImport(jobID: rescanOfJobID, preparation: preparation)
                #expect(try fixture.jobRepository.copyAttempts(jobID: previousJobID).count == 1)
                #expect(FileManager.default.fileExists(atPath: attempt.destinationPath))
            }
            try #require(updatingOlderJob != nil)
            let updatingSelectedJob = try fixture.jobRepository.withImportLock(jobID: rescanOfJobID) {
                #expect(throws: SDImportError.self) {
                    try replay.recoverInterruptedImport(jobID: rescanOfJobID, preparation: preparation)
                }
            }
            try #require(updatingSelectedJob != nil)
        }

        try replay.recoverInterruptedImport(jobID: rescanOfJobID, preparation: preparation)
        #expect(try fixture.jobRepository.copyAttempts(jobID: previousJobID).isEmpty)
        if proxyFirst {
            let afterReplay = try Insta360RescanRecovery.prepare(request: request, jobRepository: fixture.jobRepository)
            #expect(afterReplay.destinationFolders == [folder])
        }
        _ = try fixture.scanner.scan(request)
        let files = try fixture.jobRepository.fetchJobFiles(jobID: request.jobID)
        let recovery = try Insta360RescanRecovery(request: request, scannedFiles: files, jobRepository: fixture.jobRepository)
        let plan = ImportPlanBuilder(
            sessions: [], organizationPreset: .classicDatedFolders, roots: roots,
            fallbackLocation: "TEST", volumeName: "CARD", insta360Recovery: recovery
        ).plans(files: files)
        let alreadyExists = plan.filter { $0.disposition == .alreadyExists }.count
        let copies = plan.filter(\.willCopy)
        #expect(plan.allSatisfy { $0.disposition.attention != .blocking })

        if proxyFirst {
            #expect(alreadyExists == 0)
            #expect(Set(copies.compactMap(\.destinationPath).map { URL(fileURLWithPath: $0).lastPathComponent }) == Set(names))
            let originalFolderPlan = ImportPlanBuilder(
                sessions: [], organizationPreset: .classicDatedFolders, roots: originalRoots,
                fallbackLocation: "TEST", volumeName: "CARD", insta360Recovery: recovery
            ).plans(files: files)
            #expect(originalFolderPlan.filter(\.willCopy).count == 2)
            let verified = try #require(originalFolderPlan.first { $0.disposition == .alreadyExists })
            #expect(verified.isInsta360RescanMember)
            #expect(verified.destinationPath == attempt.destinationPath)

            try fixture.jobRepository.updateJobImportPlan(
                jobID: request.jobID, destinationRoots: roots, updates: plan.compactMap(\.update)
            )
            let engine = ImportEngine(
                jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
                reviewedInsta360RescanMembers: Set(plan.filter(\.isInsta360RescanMember).compactMap { $0.update?.id })
            )
            let imported = try engine.importFiles(jobID: request.jobID, requiresReviewedDestinations: true)
            #expect(imported.importedFiles == 1)
            for copy in copies {
                let destination = URL(fileURLWithPath: try #require(copy.destinationPath))
                #expect(try Data(contentsOf: destination) == Data(destination.lastPathComponent.utf8))
            }
            return
        }

        #expect(alreadyExists == (includesProxy ? 3 : 1))
        #expect(copies.count == (includesProxy ? 0 : 1))
        for copy in copies {
            let destination = try #require(copy.destinationPath)
            #expect(URL(fileURLWithPath: destination).deletingLastPathComponent().resolvingSymlinksInPath() == folder)
        }
    }

    @Test("a newer proxy copy keeps the verified destination of an earlier lens")
    func rescanPrefersEarlierLensToNewerProxy() throws {
        let fixture = try Fixture()
        let lens = "VID_20181001_210458_00_009.insv"
        let proxy = "LRV_20181001_210458_01_009.lrv"
        for name in [lens, "VID_20181001_210458_10_009.insv", proxy] {
            try fixture.writeFile(fixture.mountURL.appendingPathComponent(name), bytes: Data(name.utf8))
        }
        let roots = DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL)
        let lensFolder = fixture.videosURL.appendingPathComponent("Earlier lens", isDirectory: true)
        let proxyFolder = fixture.videosURL.appendingPathComponent("Newer proxy", isDirectory: true)
        func request(_ id: String, after previous: String? = nil) -> ScanRequest {
            ScanRequest(
                mountURL: fixture.mountURL, volumeName: "CARD", volumeUUID: "camera-card", location: "TEST",
                roots: roots, jobID: id, volumeMountPath: fixture.mountURL.path, rescanOfJobID: previous
            )
        }
        for (scan, name, folder) in [(request("lens"), lens, lensFolder), (request("proxy", after: "lens"), proxy, proxyFolder)] {
            _ = try fixture.scanner.scan(scan)
            let file = try #require(fixture.jobRepository.fetchJobFiles(jobID: scan.jobID).first { $0.filename == name })
            let destination = folder.appendingPathComponent(name)
            try fixture.writeFile(destination, bytes: Data(name.utf8))
            try fixture.jobRepository.updateFileCopyStatus(
                id: try #require(file.id), status: .copied, finalDestinationPath: destination.path
            )
            try fixture.jobRepository.updateJobStatus(id: scan.jobID, status: .failed)
        }

        let rescan = request("fresh", after: "proxy")
        let preparation = try Insta360RescanRecovery.prepare(request: rescan, jobRepository: fixture.jobRepository)
        #expect(preparation.destinationFolders == [lensFolder.resolvingSymlinksInPath()])
        _ = try fixture.scanner.scan(rescan)
        let files = try fixture.jobRepository.fetchJobFiles(jobID: rescan.jobID)
        let recovery = try Insta360RescanRecovery(request: rescan, scannedFiles: files, jobRepository: fixture.jobRepository)
        let plan = ImportPlanBuilder(
            sessions: [], organizationPreset: .classicDatedFolders, roots: roots,
            fallbackLocation: "TEST", volumeName: "CARD", insta360Recovery: recovery
        ).plans(files: files)
        #expect(plan.filter { $0.disposition == .alreadyExists }.count == 1)
        #expect(plan.filter(\.willCopy).count == 2)
        let plannedFolders = Set(plan.compactMap(\.destinationPath).map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().resolvingSymlinksInPath()
        })
        #expect(plannedFolders == [lensFolder.resolvingSymlinksInPath()])
    }

    @Test("rescan verifies destination records before treating an Insta360 pair as complete", arguments: [false, true])
    func rescanVerifiesPreviouslyRecordedLensPair(wrongLensAtDestination: Bool) throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("DCIM/Camera01", isDirectory: true)
        let names = ["VID_20181001_210458_00_009.insv", "VID_20181001_210458_10_009.insv"]
        for name in names + ["ZZZ.mp4"] {
            try fixture.writeFile(source.appendingPathComponent(name), bytes: Data(name.utf8))
        }

        let originalRoots = DestinationRoots(
            photosURL: fixture.photosURL,
            videosURL: fixture.videosURL.appendingPathComponent("Original library", isDirectory: true)
        )
        let previousJob = "interrupted-after-recording"
        _ = try fixture.scanner.scan(ScanRequest(
            mountURL: fixture.mountURL, volumeName: "CARD", volumeUUID: "camera-card",
            location: "TEST", roots: originalRoots, jobID: previousJob, volumeMountPath: fixture.mountURL.path
        ))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: previousJob)
        let previousBuilder = ImportPlanBuilder(
            sessions: [], organizationPreset: .classicDatedFolders, roots: originalRoots,
            fallbackLocation: "TEST", volumeName: "CARD"
        )
        let otherLensPath = try #require(previousBuilder.plans(files: files)[1].destinationPath)
        let otherLensURL = URL(fileURLWithPath: otherLensPath)
        let wrongBytes = Data(repeating: 0, count: names[1].utf8.count)
        if wrongLensAtDestination {
            try fixture.writeFile(otherLensURL, bytes: wrongBytes)
        }
        let previousPlans = previousBuilder.plans(files: files)
        let lastCopy = try #require(previousPlans[wrongLensAtDestination ? 0 : 1].destinationPath)
        try fixture.jobRepository.updateJobImportPlan(
            jobID: previousJob, destinationRoots: originalRoots, updates: previousPlans.compactMap(\.update)
        )
        #expect(throws: SDImportError.cancelled) {
            try fixture.importEngine.importFiles(
                jobID: previousJob, requiresReviewedDestinations: true,
                shouldCancel: { FileManager.default.fileExists(atPath: lastCopy) }
            )
        }
        let interrupted = try fixture.jobRepository.fetchJobFiles(jobID: previousJob)
        #expect(interrupted[0].copyStatus == .copied)
        #expect(interrupted[1].copyStatus == (wrongLensAtDestination ? .skipped : .copied))
        if wrongLensAtDestination {
            #expect(interrupted[1].knownSource == .destination)
        }

        let freshRoots = DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL)
        let request = ScanRequest(
            mountURL: wrongLensAtDestination ? fixture.mountURL : fixture.mountURL.appendingPathComponent("DCIM"),
            volumeName: "CARD", volumeUUID: "camera-card",
            location: "TEST", roots: freshRoots, jobID: "rescan",
            volumeMountPath: fixture.mountURL.path, rescanOfJobID: previousJob
        )
        let originalFolder = otherLensURL.deletingLastPathComponent().resolvingSymlinksInPath()
        #expect(try Insta360RescanRecovery.prepare(
            request: request, jobRepository: fixture.jobRepository
        ).destinationFolders == [originalFolder])
        _ = try fixture.scanner.scan(request)
        let scanned = try fixture.jobRepository.fetchJobFiles(jobID: request.jobID)
        let recovery = try Insta360RescanRecovery(
            request: request, scannedFiles: scanned, jobRepository: fixture.jobRepository
        )
        let original = ImportPlanBuilder(
            sessions: [], organizationPreset: .classicDatedFolders, roots: freshRoots,
            fallbackLocation: "TEST", volumeName: "CARD", insta360Recovery: recovery
        ).plans(files: scanned)
        let alternate = ImportPlanBuilder(
            sessions: [], organizationPreset: .classicDatedFolders, roots: freshRoots,
            fallbackLocation: "TEST", volumeName: "CARD",
            insta360Recovery: recovery, useOriginalInsta360Folders: false
        ).plans(files: scanned)
        if wrongLensAtDestination {
            #expect(original[0].disposition == .alreadyExists)
            #expect(original[1].disposition.attention == .blocking)
            #expect(alternate.prefix(2).allSatisfy { $0.willCopy })
        } else {
            #expect(original.prefix(2).map(\.disposition) == [.alreadyExists, .alreadyExists])
            #expect(alternate.prefix(2).map(\.disposition) == [.alreadyExists, .alreadyExists])
        }
        let paths = alternate.prefix(2).compactMap(\.destinationPath).map { URL(fileURLWithPath: $0) }
        let folders = Set(paths.map { $0.deletingLastPathComponent().resolvingSymlinksInPath() })
        #expect(paths.count == 2)
        #expect(folders.count == 1)
        #expect(folders.contains(originalFolder) == !wrongLensAtDestination)

        try fixture.jobRepository.updateJobImportPlan(
            jobID: request.jobID, destinationRoots: freshRoots, updates: alternate.compactMap(\.update)
        )
        let result = try ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            reviewedInsta360RescanMembers: Set(alternate.compactMap { $0.isInsta360RescanMember ? $0.update?.id : nil })
        ).importFiles(jobID: request.jobID, requiresReviewedDestinations: true)
        #expect(result.failedFiles == 0)
        #expect(result.importedFiles == (wrongLensAtDestination ? 2 : 1))
        for path in paths {
            #expect(try Data(contentsOf: path) == Data(path.lastPathComponent.utf8))
        }
        if wrongLensAtDestination {
            #expect(try Data(contentsOf: otherLensURL) == wrongBytes)
        }
    }

    @Test("portable receipts prevent duplicate imports on another Mac")
    func portableReceiptsWorkAcrossLocalDatabases() throws {
        let first = try Fixture()
        let source = first.mountURL.appendingPathComponent("DCIM/IMG_PORTABLE.JPG")
        try first.writeFile(source, bytes: Data("portable-image-bytes".utf8))

        let firstScanner = MediaScanner(
            captureDateReader: FixedCaptureDateReader(fixedDate: "2024-07-15"),
            jobRepository: first.jobRepository,
            dedupeRepository: first.dedupeRepository
        )
        let firstEngine = ImportEngine(
            jobRepository: first.jobRepository,
            dedupeRepository: first.dedupeRepository,
            portableReceiptsEnabled: true
        )
        _ = try firstScanner.scan(
            ScanRequest(
                mountURL: first.mountURL,
                volumeName: "CARD",
                location: "TEST",
                roots: DestinationRoots(photosURL: first.photosURL, videosURL: first.videosURL),
                reportsDirectoryURL: first.reportsURL,
                jobID: "job-portable-first",
                portableReceiptsEnabled: true
            )
        )
        let firstResult = try firstEngine.importFiles(jobID: "job-portable-first")
        #expect(firstResult.importedFiles == 1)
        #expect(firstResult.portableReceiptWarning == nil)

        let secondPool = try migratedPool()
        let secondJobRepository = JobRepository(pool: secondPool)
        let secondDedupeRepository = DedupeRepository(pool: secondPool)
        let secondPhotosURL = first.rootURL.appendingPathComponent("second-photos", isDirectory: true)
        let secondVideosURL = first.rootURL.appendingPathComponent("second-videos", isDirectory: true)
        let secondScanner = MediaScanner(
            captureDateReader: FixedCaptureDateReader(fixedDate: "2024-07-15"),
            jobRepository: secondJobRepository,
            dedupeRepository: secondDedupeRepository
        )

        let secondSummary = try secondScanner.scan(
            ScanRequest(
                mountURL: first.mountURL,
                volumeName: "CARD",
                location: "TEST",
                roots: DestinationRoots(photosURL: secondPhotosURL, videosURL: secondVideosURL),
                jobID: "job-portable-second",
                portableReceiptsEnabled: true
            )
        )
        let secondFiles = try secondJobRepository.fetchJobFiles(jobID: "job-portable-second")

        #expect(secondSummary.newFiles == 0)
        #expect(secondSummary.knownFiles == 1)
        #expect(secondSummary.portableKnownFiles == 1)
        #expect(secondFiles.first?.knownSource == .portableLedger)
    }

    @Test("import rechecks portable receipts added after scanning")
    func importRechecksPortableReceiptsAfterScan() throws {
        let fixture = try Fixture()
        let bytes = Data("stale-scan-image-bytes".utf8)
        let source = fixture.mountURL.appendingPathComponent("DCIM/IMG_STALE.JPG")
        try fixture.writeFile(source, bytes: bytes)
        _ = try fixture.scanner.scan(
            ScanRequest(
                mountURL: fixture.mountURL,
                volumeName: "CARD",
                location: "TEST",
                roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL),
                jobID: "job-portable-stale",
                portableReceiptsEnabled: true
            )
        )

        let modificationDate = try #require(
            FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date
        )
        let identity = PortableFileIdentity(
            size: Int64(bytes.count),
            modificationDate: modificationDate,
            relativePath: "DCIM/IMG_STALE.JPG"
        )
        try PortableImportReceiptLedger(sourceRootURL: fixture.mountURL).append(
            identity: identity
        )

        let photosPath = fixture.photosURL.path
        let engine = ImportEngine(
            jobRepository: fixture.jobRepository,
            dedupeRepository: fixture.dedupeRepository,
            destinationSpaceChecker: DestinationSpaceChecker { _ in
                VolumeCapacity(
                    volumeID: "no-space-needed",
                    displayPath: photosPath,
                    availableBytes: 0,
                    totalBytes: 0
                )
            },
            portableReceiptsEnabled: true
        )
        let result = try engine.importFiles(jobID: "job-portable-stale")
        let file = try #require(fixture.jobRepository.fetchJobFiles(jobID: "job-portable-stale").first)
        let maybeJob = try fixture.jobRepository.fetchJob(id: "job-portable-stale")
        let job = try #require(maybeJob)

        #expect(result.importedFiles == 0)
        #expect(result.skippedFiles == 1)
        #expect(file.copyStatus == .skipped)
        #expect(file.decision == .known)
        #expect(file.error == "already_imported_portable_receipt")
        #expect(file.knownSource == .portableLedger)
        let plan = ImportPlanBuilder(
            sessions: [],
            organizationPreset: .shootSessionsByDate,
            roots: DestinationRoots(
                photosURL: fixture.photosURL,
                videosURL: fixture.videosURL
            ),
            fallbackLocation: "TEST",
            volumeName: "CARD"
        ).plan(file: file)
        #expect(plan.status == "Other Mac")
        #expect(plan.willCopy == false)
        #expect(job.newFiles == 0)
        #expect(job.knownFiles == 1)
        #expect(
            FileManager.default.fileExists(
                atPath: fixture.photosURL
                    .appendingPathComponent("2024-07-15 TEST", isDirectory: true)
                    .appendingPathComponent("IMG_STALE.JPG")
                    .path
            ) == false
        )
    }

    @Test("import preserves receipts appended before its own ledger write")
    func importReloadsAfterInterveningPortableAppend() throws {
        let fixture = try Fixture()
        let firstSource = fixture.mountURL.appendingPathComponent("DCIM/IMG_INTERLEAVE_A.JPG")
        let secondSource = fixture.mountURL.appendingPathComponent("DCIM/IMG_INTERLEAVE_B.JPG")
        try fixture.writeFile(firstSource, bytes: Data("first-interleaved-image".utf8))
        try fixture.writeFile(secondSource, bytes: Data("second-interleaved-image".utf8))

        _ = try fixture.scanner.scan(
            ScanRequest(
                mountURL: fixture.mountURL,
                volumeName: "CARD",
                location: "TEST",
                roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL),
                reportsDirectoryURL: fixture.reportsURL,
                jobID: "job-portable-interleaved",
                portableReceiptsEnabled: true
            )
        )
        let scannedFiles = try fixture.jobRepository.fetchJobFiles(jobID: "job-portable-interleaved")
        let firstFile = try #require(scannedFiles.first)
        let secondFile = try #require(scannedFiles.dropFirst().first)
        let secondIdentity = PortableFileIdentity(
            size: secondFile.size,
            modificationTimeEpochSeconds: try #require(secondFile.modificationTimeEpochSeconds),
            relativePath: try #require(secondFile.relativePath)
        )
        let externalLedger = PortableImportReceiptLedger(sourceRootURL: fixture.mountURL)
        var firstFileProgressCount = 0
        var externalAppendError: Error?

        let result = try ImportEngine(
            jobRepository: fixture.jobRepository,
            dedupeRepository: fixture.dedupeRepository,
            portableReceiptsEnabled: true
        ).importFiles(jobID: "job-portable-interleaved") { progress in
            guard progress.currentSourcePath == firstFile.sourcePath else {
                return
            }
            firstFileProgressCount += 1
            guard firstFileProgressCount == 2 else {
                return
            }
            do {
                try externalLedger.append(identity: secondIdentity)
            } catch {
                externalAppendError = error
            }
        }

        if let externalAppendError {
            throw externalAppendError
        }
        let importedFiles = try fixture.jobRepository.fetchJobFiles(jobID: "job-portable-interleaved")
        let importedFirst = try #require(importedFiles.first { $0.id == firstFile.id })
        let importedSecond = try #require(importedFiles.first { $0.id == secondFile.id })

        #expect(firstFileProgressCount >= 2)
        #expect(result.importedFiles == 1)
        #expect(result.skippedFiles == 1)
        #expect(importedFirst.copyStatus == .copied)
        #expect(importedSecond.copyStatus == .skipped)
        #expect(importedSecond.decision == .known)
        #expect(importedSecond.knownSource == .portableLedger)
        #expect(importedSecond.error == "already_imported_portable_receipt")
    }

    @Test("source changes after scan require a rescan before portable dedupe")
    func changedSourceDoesNotMatchStalePortableReceipt() throws {
        let fixture = try Fixture()
        let originalBytes = Data("original".utf8)
        let changedBytes = Data("modified".utf8)
        #expect(originalBytes.count == changedBytes.count)
        let source = fixture.mountURL.appendingPathComponent("DCIM/IMG_CHANGED.JPG")
        try fixture.writeFile(source, bytes: originalBytes)
        _ = try fixture.scanner.scan(
            ScanRequest(
                mountURL: fixture.mountURL,
                volumeName: "CARD",
                location: "TEST",
                roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL),
                jobID: "job-portable-source-changed",
                portableReceiptsEnabled: true
            )
        )
        let scannedFile = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-portable-source-changed").first
        )
        let scannedEpoch = try #require(scannedFile.modificationTimeEpochSeconds)
        try PortableImportReceiptLedger(sourceRootURL: fixture.mountURL).append(
            identity: PortableFileIdentity(
                size: Int64(originalBytes.count),
                modificationTimeEpochSeconds: scannedEpoch,
                relativePath: "DCIM/IMG_CHANGED.JPG"
            )
        )

        try changedBytes.write(to: source)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: TimeInterval(scannedEpoch + 60))],
            ofItemAtPath: source.path
        )

        let result = try ImportEngine(
            jobRepository: fixture.jobRepository,
            dedupeRepository: fixture.dedupeRepository,
            portableReceiptsEnabled: true
        ).importFiles(jobID: "job-portable-source-changed")
        let finalFile = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-portable-source-changed").first
        )

        #expect(result.importedFiles == 0)
        #expect(result.skippedFiles == 0)
        #expect(result.failedFiles == 1)
        #expect(finalFile.copyStatus == .failed)
        #expect(finalFile.error == "source changed since scan; rescan required")
        #expect(
            FileManager.default.fileExists(atPath: scannedFile.plannedDestinationPath ?? "") == false
        )
    }

    @Test("source identity changes do not block imports when portable receipts are disabled")
    func changedSourceImportsWithoutPortableReceipts() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("DCIM/IMG_CHANGED_DEFAULT.JPG")
        try fixture.writeFile(source, bytes: Data("unchanged-image-content".utf8))
        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-source-changed-default")
        )
        let scannedFile = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-source-changed-default").first
        )
        let scannedEpoch = try #require(scannedFile.modificationTimeEpochSeconds)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: TimeInterval(scannedEpoch + 60))],
            ofItemAtPath: source.path
        )

        let result = try fixture.importEngine.importFiles(jobID: "job-source-changed-default")
        let finalFile = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-source-changed-default").first
        )

        #expect(result.importedFiles == 1)
        #expect(result.skippedFiles == 0)
        #expect(result.failedFiles == 0)
        #expect(finalFile.copyStatus == .copied)
        #expect(FileManager.default.fileExists(atPath: scannedFile.plannedDestinationPath ?? ""))
    }

    @Test("import anyway override bypasses an import-time portable receipt")
    func importAnywayBypassesPortableReceiptRecheck() throws {
        let fixture = try Fixture()
        let bytes = Data("portable-override-image-bytes".utf8)
        let source = fixture.mountURL.appendingPathComponent("DCIM/IMG_OVERRIDE.JPG")
        try fixture.writeFile(source, bytes: bytes)
        let modificationDate = try #require(
            FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date
        )
        let identity = PortableFileIdentity(
            size: Int64(bytes.count),
            modificationDate: modificationDate,
            relativePath: "DCIM/IMG_OVERRIDE.JPG"
        )
        try PortableImportReceiptLedger(sourceRootURL: fixture.mountURL).append(
            identity: identity
        )
        _ = try fixture.scanner.scan(
            ScanRequest(
                mountURL: fixture.mountURL,
                volumeName: "CARD",
                location: "TEST",
                roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL),
                jobID: "job-portable-override",
                portableReceiptsEnabled: true
            )
        )

        let file = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-portable-override").first
        )
        let fileID = try #require(file.id)
        #expect(file.knownSource == .portableLedger)
        try fixture.jobRepository.updateJobFileImportPlan(
            jobID: "job-portable-override",
            updates: [
                JobFilePlanUpdate(
                    id: fileID,
                    decision: .new,
                    destinationDirectory: nil,
                    plannedDestinationPath: nil,
                    copyStatus: .pending,
                    error: nil,
                    portableReceiptOverride: true
                )
            ]
        )

        let overriddenFile = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-portable-override").first
        )
        let builder = ImportPlanBuilder(
            sessions: [
                ImportPlanSession(
                    date: "2024-07-15",
                    label: "TEST",
                    photoCount: 1,
                    videoCount: 0,
                    unsupportedCount: 0,
                    includePhotos: true,
                    includeVideos: false,
                    includeSidecars: false
                )
            ],
            organizationPreset: .shootSessionsByDate,
            roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL),
            fallbackLocation: "TEST",
            volumeName: "CARD"
        )
        try fixture.jobRepository.updateJobFileImportPlan(
            jobID: "job-portable-override",
            updates: builder.updates(files: [overriddenFile])
        )
        let replannedFile = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-portable-override").first
        )
        #expect(replannedFile.portableReceiptOverride == true)

        let result = try ImportEngine(
            jobRepository: fixture.jobRepository,
            dedupeRepository: fixture.dedupeRepository,
            portableReceiptsEnabled: true
        ).importFiles(jobID: "job-portable-override")

        #expect(result.importedFiles == 1)
        #expect(result.skippedFiles == 0)
        let importedFile = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-portable-override").first
        )
        let finalDestinationPath = try #require(importedFile.finalDestinationPath)
        #expect(
            FileManager.default.fileExists(atPath: finalDestinationPath)
        )
    }

    @Test("one-time re-import preserves history and respects the reviewed destination",
          arguments: [KnownFileSource.localLedger, .portableLedger])
    func reimportSelectedHistoryMatch(_ history: KnownFileSource) throws {
        let fixture = try Fixture()
        let bytes = Data("source image".utf8)
        let filenames = ["Selected.JPG", "Skipped.JPG"]
        for filename in filenames {
            let source = fixture.mountURL.appendingPathComponent(filename)
            try fixture.writeFile(source, bytes: bytes)
            if history == .portableLedger {
                try PortableImportReceiptLedger(sourceRootURL: fixture.mountURL).append(
                    identity: PortableFileIdentity(
                        size: Int64(bytes.count),
                        modificationTimeEpochSeconds: 1_700_000_000,
                        relativePath: filename
                    )
                )
            }
        }
        if history == .localLedger {
            _ = try fixture.scanner.scan(fixture.scanRequest(jobID: "original"))
            #expect(try fixture.importEngine.importFiles(jobID: "original").importedFiles == 2)
        }
        let destination = fixture.rootURL.appendingPathComponent("SecondDestination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let builder = ImportPlanBuilder(
            sessions: [],
            organizationPreset: .classicDatedFolders,
            roots: DestinationRoots(photosURL: destination, videosURL: destination),
            fallbackLocation: "TEST",
            volumeName: "CARD"
        )
        let request = fixture.scanRequest(jobID: "reimport", portableReceiptsEnabled: true)
        _ = try fixture.scanner.scan(request)
        let initial = try fixture.jobRepository.fetchJobFiles(jobID: "reimport")
        #expect(initial.count == 2)
        #expect(initial.allSatisfy { $0.knownSource == history })
        let selected = try #require(initial.first { $0.filename == filenames[0] })
        let id = try #require(selected.id)

        let cancellation = ReimportSelectionCancellation()
        let observer = CancelReimportOnFirstWrite(cancellation: cancellation)
        fixture.pool.add(transactionObserver: observer)
        #expect(throws: CancellationError.self) {
            try fixture.jobRepository.setReimportSelection(
                jobID: "reimport", fileIDs: [id], requested: true, cancellation: cancellation
            )
        }
        fixture.pool.remove(transactionObserver: observer)
        #expect(try fixture.jobRepository.fetchJobFiles(jobID: "reimport") == initial)

        func setSelection(_ requested: Bool) throws -> [JobFileRecord] {
            try fixture.jobRepository.setReimportSelection(jobID: "reimport", fileIDs: [id], requested: requested)
        }
        #expect(try builder.plans(files: setSelection(true)).filter(\.willCopy).count == 1)
        #expect(try builder.plans(files: setSelection(false)).allSatisfy { !$0.willCopy })
        let committed = ReimportSelectionCancellation()
        let files = try fixture.jobRepository.setReimportSelection(
            jobID: "reimport", fileIDs: [id], requested: true, cancellation: committed
        )
        #expect(!committed.canCancel)
        #expect(!committed.cancel())
        let plans = builder.plans(files: files, refreshedHistory: [id: .known(history)])
        let selectedPlan = try #require(plans.first { $0.update?.id == id })
        #expect(selectedPlan.willCopy)
        #expect(plans.filter(\.willCopy).count == 1)
        let selectedDestination = URL(fileURLWithPath: try #require(selectedPlan.destinationPath))
        try fixture.jobRepository.updateJobFileImportPlan(jobID: "reimport", updates: plans.compactMap(\.update))
        let result = try ImportEngine(
            jobRepository: fixture.jobRepository,
            dedupeRepository: fixture.dedupeRepository,
            portableReceiptsEnabled: true,
            reviewedDestinations: ReviewedImportDestinations(plans: plans)
        ).importFiles(jobID: "reimport", requiresReviewedDestinations: true)
        #expect(result.importedFiles == 1)
        #expect(try Data(contentsOf: selectedDestination) == bytes)
        let imported = try fixture.jobRepository.fetchJobFiles(jobID: "reimport")
        #expect(imported.first { $0.filename == filenames[1] }?.copyStatus == .skipped)

        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: "fresh", portableReceiptsEnabled: true))
        let fresh = try fixture.jobRepository.fetchJobFiles(jobID: "fresh")
        #expect(fresh.allSatisfy { $0.decision == .known && $0.reimportRequested != true })
        let knownAgain = try #require(fresh.first { $0.filename == filenames[0] }?.id)
        let selectedAgain = try fixture.jobRepository.setReimportSelection(
            jobID: "fresh", fileIDs: [knownAgain], requested: true
        )
        let prepared = builder.plans(files: selectedAgain)
        #expect(prepared.first { $0.update?.id == knownAgain }?.disposition == .alreadyExists)
        try fixture.jobRepository.updateJobImportPlan(
            jobID: "fresh", destinationRoots: builder.roots, updates: prepared.compactMap(\.update)
        )
        try FileManager.default.removeItem(at: selectedDestination)
        if history == .portableLedger {
            #expect(try fixture.dedupeRepository.forgetImportedFiles(jobID: "reimport") == 1)
        }
        let cleared = try fixture.jobRepository.setReimportSelection(
            jobID: "fresh", fileIDs: [knownAgain], requested: false
        )
        #expect(cleared.first { $0.id == knownAgain }?.knownSource == .destination)
        let refreshed = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            portableReceiptsEnabled: true
        ).refreshedReviewHistory(files: cleared, sourcePath: fixture.mountURL.path)
        #expect(builder.plans(files: cleared, refreshedHistory: refreshed)
            .first { $0.update?.id == knownAgain }?.disposition == .known(history))
    }

    @Test("import uses persisted epoch instead of parsing the display timestamp")
    func importPortableIdentityUsesPersistedEpoch() throws {
        let fixture = try Fixture()
        let bytes = Data("epoch-identity-image-bytes".utf8)
        let source = fixture.mountURL.appendingPathComponent("DCIM/IMG_EPOCH.JPG")
        try fixture.writeFile(source, bytes: bytes)
        let modificationDate = try #require(
            FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date
        )
        let epochSeconds = Int64(floor(modificationDate.timeIntervalSince1970))
        let relativePath = "DCIM/IMG_EPOCH.JPG"
        let identity = PortableFileIdentity(
            size: Int64(bytes.count),
            modificationTimeEpochSeconds: epochSeconds,
            relativePath: relativePath
        )
        try PortableImportReceiptLedger(sourceRootURL: fixture.mountURL).append(identity: identity)

        let jobID = "job-portable-epoch"
        try fixture.jobRepository.insertJob(
            ImportJob(
                id: jobID,
                createdAt: Date(),
                mountPath: fixture.mountURL.path,
                volumeName: "CARD",
                location: "TEST",
                photosRoot: fixture.photosURL.path,
                videosRoot: fixture.videosURL.path,
                status: .scanned,
                scannedFiles: 1,
                newFiles: 1
            )
        )
        let destinationDirectory = fixture.photosURL.appendingPathComponent("2024-07-15 TEST")
        try fixture.jobRepository.insertJobFile(
            JobFileRecord(
                jobID: jobID,
                sourcePath: source.path,
                relativePath: relativePath,
                filename: "IMG_EPOCH.JPG",
                ext: ".jpg",
                size: Int64(bytes.count),
                modificationDateString: "1970-01-01T00:00:00",
                modificationTimeEpochSeconds: epochSeconds,
                mediaKind: .photo,
                fingerprint: nil,
                captureDate: "2024-07-15",
                decision: .new,
                destinationDirectory: destinationDirectory.path,
                plannedDestinationPath: destinationDirectory.appendingPathComponent("IMG_EPOCH.JPG").path,
                copyStatus: .pending
            )
        )

        let result = try ImportEngine(
            jobRepository: fixture.jobRepository,
            dedupeRepository: fixture.dedupeRepository,
            portableReceiptsEnabled: true
        ).importFiles(jobID: jobID)

        #expect(result.importedFiles == 0)
        #expect(result.skippedFiles == 1)
        let file = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        #expect(file.knownSource == .portableLedger)
    }

    @Test("enabling portable receipts backfills local dedupe history")
    func portableReceiptsBackfillLocalHistory() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_BACKFILL.JPG")
        let secondSource = fixture.mountURL.appendingPathComponent("IMG_BACKFILL_2.JPG")
        try fixture.writeFile(source, bytes: Data("backfill-image-bytes".utf8))
        try fixture.writeFile(secondSource, bytes: Data("second-backfill-image-bytes".utf8))

        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: "job-backfill-import"))
        _ = try fixture.importEngine.importFiles(jobID: "job-backfill-import")
        let ledger = PortableImportReceiptLedger(sourceRootURL: fixture.mountURL)
        #expect(FileManager.default.fileExists(atPath: ledger.ledgerURL.path) == false)

        let summary = try fixture.scanner.scan(
            ScanRequest(
                mountURL: fixture.mountURL,
                volumeName: "CARD",
                location: "TEST",
                roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL),
                jobID: "job-backfill-scan",
                portableReceiptsEnabled: true
            )
        )

        #expect(summary.knownFiles == 2)
        #expect(summary.portableKnownFiles == 0)
        #expect(try ledger.load().fingerprints.count == 2)
    }

    @Test("portable backfill requires an exact source path match")
    func portableBackfillRejectsNormalizedPathCollision() throws {
        let fixture = try Fixture()
        let bytes = Data("case-sensitive-backfill".utf8)
        let originalSource = fixture.mountURL.appendingPathComponent("DCIM/IMG_CASE.JPG")
        try fixture.writeFile(originalSource, bytes: bytes)
        let modificationDate = try #require(
            FileManager.default.attributesOfItem(atPath: originalSource.path)[.modificationDate]
                as? Date
        )

        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: "job-backfill-original"))
        _ = try fixture.importEngine.importFiles(jobID: "job-backfill-original")

        try FileManager.default.removeItem(at: originalSource)
        let caseDistinctSource = fixture.mountURL.appendingPathComponent("DCIM/img_case.jpg")
        try fixture.writeFile(caseDistinctSource, bytes: bytes)
        try FileManager.default.setAttributes(
            [.modificationDate: modificationDate],
            ofItemAtPath: caseDistinctSource.path
        )

        let ledger = PortableImportReceiptLedger(sourceRootURL: fixture.mountURL)
        let summary = try fixture.scanner.scan(
            ScanRequest(
                mountURL: fixture.mountURL,
                volumeName: "CARD",
                location: "TEST",
                roots: DestinationRoots(
                    photosURL: fixture.photosURL,
                    videosURL: fixture.videosURL
                ),
                jobID: "job-backfill-case-collision",
                portableReceiptsEnabled: true
            )
        )
        let file = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-backfill-case-collision").first
        )

        #expect(summary.knownFiles == 1)
        #expect(file.knownSource == .localLedger)
        #expect(try ledger.load().fingerprints.isEmpty)
        #expect(FileManager.default.fileExists(atPath: ledger.ledgerURL.path) == false)
    }

    @Test("invalid portable ledger warns but does not fail the scan")
    func invalidPortableLedgerDoesNotFailScan() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_WARNING.JPG")
        try fixture.writeFile(source, bytes: Data("warning-image-bytes".utf8))
        let ledger = PortableImportReceiptLedger(sourceRootURL: fixture.mountURL)
        try FileManager.default.createDirectory(at: ledger.ledgerURL, withIntermediateDirectories: true)

        let summary = try fixture.scanner.scan(
            ScanRequest(
                mountURL: fixture.mountURL,
                volumeName: "CARD",
                location: "TEST",
                roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL),
                jobID: "job-portable-warning",
                portableReceiptsEnabled: true
            )
        )

        #expect(summary.newFiles == 1)
        #expect(summary.portableReceiptWarning?.contains("unavailable") == true)
    }

    @Test("oversized portable ledger retains raw size for live language changes")
    func oversizedPortableLedgerRetainsWarningSize() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_OVERSIZED.JPG")
        try fixture.writeFile(source, bytes: Data("synthetic-image-bytes".utf8))
        let ledger = PortableImportReceiptLedger(sourceRootURL: fixture.mountURL)
        try FileManager.default.createDirectory(
            at: ledger.ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        #expect(FileManager.default.createFile(atPath: ledger.ledgerURL.path, contents: nil))
        let oversizedBytes: Int64 = 64 * 1_024 * 1_024 + 1
        let handle = try FileHandle(forWritingTo: ledger.ledgerURL)
        try handle.truncate(atOffset: UInt64(oversizedBytes))
        try handle.close()

        let summary = try fixture.scanner.scan(
            ScanRequest(
                mountURL: fixture.mountURL, volumeName: "CARD", location: "TEST",
                roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL),
                jobID: "job-oversized-portable-ledger", portableReceiptsEnabled: true
            )
        )
        #expect(summary.newFiles == 1)
        #expect(summary.portableReceiptSizeWarning == .ledgerTooLarge(oversizedBytes))
    }

    @Test(
        "read-only source imports successfully with a portable history warning",
        .enabled(if: geteuid() != 0, "root bypasses POSIX write permissions")
    )
    func readOnlySourceDoesNotFailImport() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_READ_ONLY.JPG")
        try fixture.writeFile(source, bytes: Data("read-only-image-bytes".utf8))

        let scanner = MediaScanner(
            captureDateReader: FixedCaptureDateReader(fixedDate: "2024-07-15"),
            jobRepository: fixture.jobRepository,
            dedupeRepository: fixture.dedupeRepository
        )
        _ = try scanner.scan(
            ScanRequest(
                mountURL: fixture.mountURL,
                volumeName: "CARD",
                location: "TEST",
                roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL),
                jobID: "job-read-only",
                portableReceiptsEnabled: true
            )
        )

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555],
            ofItemAtPath: fixture.mountURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: fixture.mountURL.path
            )
        }

        let engine = ImportEngine(
            jobRepository: fixture.jobRepository,
            dedupeRepository: fixture.dedupeRepository,
            portableReceiptsEnabled: true
        )
        let result = try engine.importFiles(jobID: "job-read-only")

        #expect(result.importedFiles == 1)
        #expect(result.failedFiles == 0)
        #expect(result.portableReceiptWarning?.contains("could not be updated") == true)
    }

    @Test("scanner recognizes common camera RAW extensions")
    func scannerRecognizesCommonCameraRawExtensions() throws {
        let fixture = try Fixture()
        for filename in ["SONY_0001.ARW", "CANON_0001.CR2", "CANON_0002.CR3", "NIKON_0001.NEF", "FUJI_0001.RAF"] {
            try fixture.writeFile(
                fixture.mountURL.appendingPathComponent("DCIM/100MEDIA/\(filename)"),
                bytes: Data("raw-\(filename)".utf8)
            )
        }

        let summary = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-camera-raw")
        )
        let files = try fixture.jobRepository.fetchJobFiles(jobID: "job-camera-raw")

        #expect(summary.scannedFiles == 5)
        #expect(summary.newFiles == 5)
        #expect(summary.unsupportedFiles == 0)
        #expect(files.allSatisfy { $0.mediaKind == .photo })
    }

    @Test("same size and mtime camera neighbors both import")
    func sameSizeAndMtimeNeighborsBothImport() throws {
        let fixture = try Fixture()
        let first = fixture.mountURL.appendingPathComponent("DCIM/100MSDCF/DSC03912.ARW")
        let second = fixture.mountURL.appendingPathComponent("DCIM/100MSDCF/DSC03913.ARW")
        try fixture.writeFile(first, bytes: Data(repeating: 1, count: 1024))
        try fixture.writeFile(second, bytes: Data(repeating: 2, count: 1024))

        let summary1 = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-neighbor-collision")
        )
        let result = try fixture.importEngine.importFiles(jobID: "job-neighbor-collision")

        #expect(summary1.newFiles == 2)
        #expect(summary1.knownFiles == 0)
        #expect(result.importedFiles == 2)
        #expect(result.skippedFiles == 0)
        #expect(
            FileManager.default.fileExists(
                atPath: fixture.photosURL
                    .appendingPathComponent("2024-07-15 TEST", isDirectory: true)
                    .appendingPathComponent("DSC03912.ARW")
                    .path
            )
        )
        #expect(
            FileManager.default.fileExists(
                atPath: fixture.photosURL
                    .appendingPathComponent("2024-07-15 TEST", isDirectory: true)
                    .appendingPathComponent("DSC03913.ARW")
                    .path
            )
        )

        let summary2 = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-neighbor-rescan")
        )

        #expect(summary2.newFiles == 0)
        #expect(summary2.knownFiles == 2)
    }

    @Test("scanner ignores camera index files")
    func scannerIgnoresCameraIndexFiles() throws {
        let fixture = try Fixture()
        let video = fixture.mountURL.appendingPathComponent("PRIVATE/M4ROOT/CLIP/C0001.MP4")
        let mediaPro = fixture.mountURL.appendingPathComponent("PRIVATE/M4ROOT/MEDIAPRO.XML")
        let database = fixture.mountURL.appendingPathComponent("PRIVATE/DATABASE/DATABASE.BIN")
        try fixture.writeFile(video, bytes: Data("sample-video-bytes".utf8))
        try fixture.writeFile(mediaPro, bytes: Data("<mediapro />".utf8))
        try fixture.writeFile(database, bytes: Data([0, 1, 2, 3]))

        let summary = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-ignore-index")
        )
        let files = try fixture.jobRepository.fetchJobFiles(jobID: "job-ignore-index")

        #expect(summary.scannedFiles == 1)
        #expect(summary.newFiles == 1)
        #expect(summary.unsupportedFiles == 0)
        #expect(files.map(\.filename) == ["C0001.MP4"])
    }

    @Test("scanner classifies existing different destination as conflict and import copies with suffix")
    func conflictDestinationCopiesWithSuffix() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_0001.JPG")
        try fixture.writeFile(source, bytes: Data("sample-image-bytes".utf8))

        let destinationDirectory = fixture.photosURL.appendingPathComponent("2024-07-15 TEST", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let existingDestination = destinationDirectory.appendingPathComponent("IMG_0001.JPG")
        try Data("different-existing-file".utf8).write(to: existingDestination)

        let summary = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-conflict")
        )
        let result = try fixture.importEngine.importFiles(jobID: "job-conflict")

        #expect(summary.conflictFiles == 1)
        #expect(result.importedFiles == 1)
        #expect(
            FileManager.default.fileExists(
                atPath: destinationDirectory
                    .appendingPathComponent("IMG_0001-copy-1.JPG")
                    .path
            )
        )
    }

    @Test("Insta360 destination conflicts never create renamed proprietary files")
    func insta360ConflictBlocksImportWithoutRename() throws {
        let fixture = try Fixture()
        let filename = "VID_20181001_210458_00_007.insv"
        let source = fixture.mountURL.appendingPathComponent("DCIM/Camera01/\(filename)")
        try fixture.writeFile(source, bytes: Data("new-insta360-video".utf8))

        let destinationDirectory = fixture.videosURL
            .appendingPathComponent("2024-07-15 TEST", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let existingDestination = destinationDirectory.appendingPathComponent(filename)
        try Data("different-existing-video".utf8).write(to: existingDestination)

        let summary = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-insta360-conflict")
        )
        let scanned = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-insta360-conflict").first
        )

        #expect(summary.conflictFiles == 1)
        #expect(scanned.copyStatus == .skipped)
        #expect(scanned.error == "destination_filename_conflict")

        let fileID = try #require(scanned.id)
        try fixture.jobRepository.updateJobFileImportPlan(
            jobID: "job-insta360-conflict",
            updates: [
                JobFilePlanUpdate(
                    id: fileID,
                    decision: .conflict,
                    destinationDirectory: destinationDirectory.path,
                    plannedDestinationPath: existingDestination.path,
                    copyStatus: .pending,
                    error: nil
                )
            ]
        )

        #expect(throws: SDImportError.destinationFilenameConflict(existingDestination.path)) {
            try fixture.importEngine.importFiles(jobID: "job-insta360-conflict")
        }
        #expect(
            FileManager.default.fileExists(
                atPath: destinationDirectory
                    .appendingPathComponent("VID_20181001_210458_00_007-copy-1.insv")
                    .path
            ) == false
        )
    }

    @Test("Insta360 runtime preflight blocks duplicate member destinations before copying")
    func insta360RuntimePreflightBlocksWholeRecording() throws {
        let fixture = try Fixture()
        let directory = fixture.mountURL.appendingPathComponent("DCIM/Camera01", isDirectory: true)
        for filename in [
            "VID_20181001_210458_00_012.insv",
            "LRV_20181001_210458_01_012.lrv"
        ] {
            try fixture.writeFile(
                directory.appendingPathComponent(filename),
                bytes: Data(filename.utf8)
            )
        }

        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: "job-insta360-runtime-preflight"))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: "job-insta360-runtime-preflight")
        let duplicateDestination = fixture.videosURL
            .appendingPathComponent("2024-07-15 TEST", isDirectory: true)
            .appendingPathComponent("recording.insv", isDirectory: false)
        let updates = try files.map { file in
            JobFilePlanUpdate(
                id: try #require(file.id),
                decision: .new,
                destinationDirectory: duplicateDestination.deletingLastPathComponent().path,
                plannedDestinationPath: duplicateDestination.path,
                copyStatus: .pending,
                error: nil
            )
        }
        try fixture.jobRepository.updateJobImportPlan(
            jobID: "job-insta360-runtime-preflight",
            destinationRoots: nil,
            updates: updates
        )

        #expect(throws: SDImportError.destinationFilenameConflict(duplicateDestination.path)) {
            try fixture.importEngine.importFiles(jobID: "job-insta360-runtime-preflight")
        }
        #expect(FileManager.default.fileExists(atPath: duplicateDestination.path) == false)
        let finalFiles = try fixture.jobRepository.fetchJobFiles(jobID: "job-insta360-runtime-preflight")
        #expect(finalFiles.allSatisfy { $0.copyStatus == .pending })
    }

    @Test("Insta360 progress keeps the failed member detail when a later member copies")
    func insta360ProgressKeepsFailureDetail() throws {
        let fixture = try Fixture()
        let directory = fixture.mountURL.appendingPathComponent("DCIM/Camera01", isDirectory: true)
        let masterName = "VID_20181001_210458_00_013.insv"
        let proxyName = "LRV_20181001_210458_01_013.lrv"
        for filename in [masterName, proxyName] {
            try fixture.writeFile(
                directory.appendingPathComponent(filename),
                bytes: Data(filename.utf8)
            )
        }

        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: "job-insta360-progress-failure"))
        #expect(try !fixture.jobRepository.hasCopiedFiles(jobID: "job-insta360-progress-failure"))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: "job-insta360-progress-failure")
        let builder = ImportPlanBuilder(
            sessions: [
                ImportPlanSession(
                    date: "2024-07-15",
                    label: "TEST",
                    photoCount: 0,
                    videoCount: 1,
                    unsupportedCount: 0,
                    includePhotos: false,
                    includeVideos: true,
                    includeSidecars: false
                )
            ],
            organizationPreset: .classicDatedFolders,
            roots: DestinationRoots(photosURL: fixture.photosURL, videosURL: fixture.videosURL),
            fallbackLocation: "TEST",
            volumeName: "CARD"
        )
        try fixture.jobRepository.updateJobImportPlan(
            jobID: "job-insta360-progress-failure",
            destinationRoots: nil,
            updates: builder.updates(files: files)
        )
        try FileManager.default.removeItem(at: directory.appendingPathComponent(masterName))

        var finalProgress: ImportProgress?
        _ = try fixture.importEngine.importFiles(
            jobID: "job-insta360-progress-failure",
            onProgress: { finalProgress = $0 }
        )
        let event = try #require(finalProgress?.recentFiles.first)

        // The failed recording counts as zero imports but the surviving file can still be verified.
        #expect(try fixture.jobRepository.fetchJob(id: "job-insta360-progress-failure")?.importedFiles == 0)
        #expect(try fixture.jobRepository.hasCopiedFiles(jobID: "job-insta360-progress-failure"))
        #expect(finalProgress?.recentFiles.count == 1)
        #expect(event.status == .failed)
        #expect(event.detail == "source file missing")
        #expect(event.destinationPath?.hasSuffix(masterName) == true)
        #expect(event.memberCount == 2)
    }

    @Test("missing source after scan records a failed file")
    func missingSourceRecordsFailedFile() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_0001.JPG")
        try fixture.writeFile(source, bytes: Data("sample-image-bytes".utf8))

        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-missing-source")
        )
        try FileManager.default.removeItem(at: source)

        let result = try fixture.importEngine.importFiles(jobID: "job-missing-source")
        let files = try fixture.jobRepository.fetchJobFiles(jobID: "job-missing-source")

        #expect(result.failedFiles == 1)
        #expect(files.first?.copyStatus == .failed)
        #expect(files.first?.error == "source file missing")
    }

    @Test("copy verification failures retain localized detail in progress and history")
    func copyFailureUsesLocalizedDetail() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let source = fixture.mountURL.appendingPathComponent("IMG_100%.JPG")
        try fixture.writeFile(source, bytes: Data(repeating: 1, count: 12))
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: "job-copy-failure"))
        // A source changing after scan causes real CopyEngine size verification to fail.
        try fixture.writeFile(source, bytes: Data(repeating: 1, count: 4))

        var events: [ImportProgressFileEvent] = []
        let result = try fixture.importEngine.importFiles(jobID: "job-copy-failure") { progress in
            events.append(contentsOf: progress.recentFiles)
        }
        let files = try fixture.jobRepository.fetchJobFiles(jobID: "job-copy-failure")
        let expected: Int64 = 12, actual: Int64 = 4
        let detail = L10n.tr("Copy verification failed: expected \(expected) bytes, found \(actual) bytes.")

        #expect(result.failedFiles == 1)
        #expect(result.importedFiles == 0)
        #expect(files.first?.copyStatus == .failed)
        #expect(files.first?.error == detail)
        #expect(events.contains { $0.status == .failed && $0.detail == detail })
        let destinationPath = try #require(files.first?.plannedDestinationPath)
        #expect(!FileManager.default.fileExists(atPath: destinationPath))
    }

    @Test("import emits byte progress speed and current file")
    func importEmitsProgressDetails() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_0002.JPG")
        try fixture.writeFile(source, bytes: Data(repeating: 7, count: 3 * 1024 * 1024))

        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-progress")
        )

        var progressEvents: [ImportProgress] = []
        let result = try fixture.importEngine.importFiles(jobID: "job-progress") { progress in
            progressEvents.append(progress)
        }

        let finalProgress = try #require(progressEvents.last)
        #expect(result.importedFiles == 1)
        #expect(progressEvents.count >= 3)
        #expect(progressEvents.contains { $0.currentFilename == "IMG_0002.JPG" })
        #expect(progressEvents.contains { $0.currentDestinationPath?.hasSuffix("IMG_0002.JPG") == true })
        #expect(finalProgress.destinationDirectories.count == 1)
        #expect(finalProgress.destinationDirectories.first?.hasSuffix("2024-07-15 TEST") == true)
        #expect(finalProgress.status == "completed")
        #expect(finalProgress.percent == 100)
        #expect(finalProgress.processedBytes == finalProgress.totalBytes)
        #expect(finalProgress.throughputBytesPerSecond > 0)
        #expect(
            finalProgress.recentFiles.contains {
                $0.filename == "IMG_0002.JPG" && $0.status == .copied && $0.detail == "Size checked"
            }
        )

        let report = try String(contentsOf: fixture.reportsURL.appendingPathComponent("job-progress.md"))
        #expect(report.contains("## Copied Files"))
        #expect(report.contains("Copied"))
    }

    @Test("import checks destination space before copying")
    func importChecksDestinationSpaceBeforeCopying() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_FULL.JPG")
        try fixture.writeFile(source, bytes: Data(repeating: 7, count: 1_024))

        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-no-space")
        )

        let photosPath = fixture.photosURL.path
        let constrainedEngine = ImportEngine(
            jobRepository: fixture.jobRepository,
            dedupeRepository: fixture.dedupeRepository,
            destinationSpaceChecker: DestinationSpaceChecker { _ in
                VolumeCapacity(
                    volumeID: "photos-volume",
                    displayPath: photosPath,
                    availableBytes: 512,
                    totalBytes: 1_024
                )
            }
        )

        do {
            _ = try constrainedEngine.importFiles(jobID: "job-no-space")
            Issue.record("import should have failed before copying")
        } catch SDImportError.insufficientDestinationSpace(let path, let requiredBytes, let availableBytes) {
            #expect(path == fixture.photosURL.path)
            #expect(requiredBytes == 1_024)
            #expect(availableBytes == 512)
        }

        let maybeJob = try fixture.jobRepository.fetchJob(id: "job-no-space")
        let job = try #require(maybeJob)
        #expect(job.status == .scanned)
        #expect(
            FileManager.default.fileExists(
                atPath: fixture.photosURL
                    .appendingPathComponent("2024-07-15 TEST", isDirectory: true)
                    .appendingPathComponent("IMG_FULL.JPG")
                    .path
            ) == false
        )
    }

    @Test("import space check ignores files already imported after scan")
    func importSpaceCheckIgnoresFilesAlreadyImportedAfterScan() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_DEDUPE.JPG")
        try fixture.writeFile(source, bytes: Data(repeating: 7, count: 1_024))

        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-first")
        )
        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-second")
        )
        _ = try fixture.importEngine.importFiles(jobID: "job-first")

        let photosPath = fixture.photosURL.path
        let constrainedEngine = ImportEngine(
            jobRepository: fixture.jobRepository,
            dedupeRepository: fixture.dedupeRepository,
            destinationSpaceChecker: DestinationSpaceChecker { _ in
                VolumeCapacity(
                    volumeID: "tiny",
                    displayPath: photosPath,
                    availableBytes: 0,
                    totalBytes: 1_024
                )
            }
        )
        let result = try constrainedEngine.importFiles(jobID: "job-second")
        let maybeJob = try fixture.jobRepository.fetchJob(id: "job-second")
        let job = try #require(maybeJob)
        let file = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-second").first
        )

        #expect(result.importedFiles == 0)
        #expect(result.skippedFiles == 1)
        #expect(result.failedFiles == 0)
        #expect(file.decision == .known)
        #expect(file.knownSource == .localLedger)
        #expect(job.newFiles == 0)
        #expect(job.knownFiles == 1)
    }

    @Test("import-time destination matches refresh known job totals")
    func importTimeDestinationMatchRefreshesDecisionTotals() throws {
        let fixture = try Fixture()
        let bytes = Data("late-destination-match".utf8)
        let source = fixture.mountURL.appendingPathComponent("IMG_LATE_DESTINATION.JPG")
        try fixture.writeFile(source, bytes: bytes)

        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-late-destination")
        )
        let scannedFile = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-late-destination").first
        )
        let plannedDestinationPath = try #require(scannedFile.plannedDestinationPath)
        let destination = URL(fileURLWithPath: plannedDestinationPath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try bytes.write(to: destination)
        let sourceModificationDate = try #require(
            FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date
        )
        try FileManager.default.setAttributes(
            [.modificationDate: sourceModificationDate],
            ofItemAtPath: destination.path
        )

        let result = try fixture.importEngine.importFiles(jobID: "job-late-destination")
        let file = try #require(
            fixture.jobRepository.fetchJobFiles(jobID: "job-late-destination").first
        )
        let maybeJob = try fixture.jobRepository.fetchJob(id: "job-late-destination")
        let job = try #require(maybeJob)

        #expect(result.importedFiles == 0)
        #expect(result.skippedFiles == 1)
        #expect(file.decision == .known)
        #expect(file.knownSource == .destination)
        #expect(job.newFiles == 0)
        #expect(job.knownFiles == 1)
    }

    @Test("replanned import copies to changed destination roots")
    func replannedImportCopiesToChangedDestinationRoots() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_REPLAN.JPG")
        try fixture.writeFile(source, bytes: Data("replan-image-bytes".utf8))

        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-replan")
        )

        let changedPhotosURL = fixture.rootURL.appendingPathComponent("changed-photos", isDirectory: true)
        let changedVideosURL = fixture.rootURL.appendingPathComponent("changed-videos", isDirectory: true)
        let changedRoots = DestinationRoots(photosURL: changedPhotosURL, videosURL: changedVideosURL)
        let files = try fixture.jobRepository.fetchJobFiles(jobID: "job-replan")
        let builder = ImportPlanBuilder(
            sessions: [
                ImportPlanSession(
                    date: "2024-07-15",
                    label: "CHANGED",
                    photoCount: 1,
                    videoCount: 0,
                    unsupportedCount: 0,
                    includePhotos: true,
                    includeVideos: false,
                    includeSidecars: false
                )
            ],
            organizationPreset: .classicDatedFolders,
            roots: changedRoots,
            fallbackLocation: "CHANGED",
            volumeName: "CARD"
        )

        try fixture.jobRepository.updateJobImportPlan(
            jobID: "job-replan",
            destinationRoots: changedRoots,
            updates: builder.updates(files: files)
        )
        let result = try fixture.importEngine.importFiles(jobID: "job-replan")
        let changedDestination = changedPhotosURL
            .appendingPathComponent("2024-07-15 CHANGED", isDirectory: true)
            .appendingPathComponent("IMG_REPLAN.JPG")
        let originalDestination = fixture.photosURL
            .appendingPathComponent("2024-07-15 TEST", isDirectory: true)
            .appendingPathComponent("IMG_REPLAN.JPG")
        let maybeJob = try fixture.jobRepository.fetchJob(id: "job-replan")
        let job = try #require(maybeJob)
        let importedFiles = try fixture.jobRepository.fetchJobFiles(jobID: "job-replan")
        let importedFile = try #require(importedFiles.first)

        #expect(result.importedFiles == 1)
        #expect(FileManager.default.fileExists(atPath: changedDestination.path))
        #expect(FileManager.default.fileExists(atPath: originalDestination.path) == false)
        #expect(job.photosRoot == changedPhotosURL.path)
        #expect(job.videosRoot == changedVideosURL.path)
        #expect(importedFile.finalDestinationPath == changedDestination.path)
    }

    @Test("destination-only matches are copied after choosing a new destination")
    func replanningRechecksDestinationOnlyMatches() throws {
        let fixture = try Fixture()
        let jobID = "job-destination-only-replan"
        let filename = "IMG_DESTINATION_ONLY.JPG"
        let data = Data("destination-only-match".utf8)
        let source = fixture.mountURL.appendingPathComponent(filename)
        let original = fixture.photosURL.appendingPathComponent("2024-07-15 TEST/\(filename)")
        try fixture.writeFile(source, bytes: data)
        try fixture.writeFile(original, bytes: data)
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        #expect(files.first?.knownSource == .destination)

        let replacement = fixture.rootURL.appendingPathComponent("new-photos", isDirectory: true)
        let roots = DestinationRoots(photosURL: replacement, videosURL: fixture.videosURL)
        let builder = ImportPlanBuilder(
            sessions: [], mediaSelection: .photosOnly, organizationPreset: .classicDatedFolders,
            roots: roots, fallbackLocation: "TEST", volumeName: "CARD"
        )
        let plans = builder.plans(files: files)
        #expect(plans.first?.willCopy == true)
        try fixture.jobRepository.updateJobImportPlan(
            jobID: jobID, destinationRoots: roots, updates: plans.compactMap(\.update)
        )
        let pending = try fixture.jobRepository.pendingFilesForImport(jobID: jobID)
        #expect(pending.count == 1)
        #expect(pending.first?.knownSource == nil)
        let result = try fixture.importEngine.importFiles(jobID: jobID, requiresReviewedDestinations: true)
        let imported = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        let finalPath = try #require(imported.finalDestinationPath)
        #expect(result.importedFiles == 1)
        #expect(finalPath.hasPrefix(replacement.path + "/"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: finalPath)) == data)
        #expect(try Data(contentsOf: original) == data)
    }

    @Test("reviewed imports stop if an unreviewed destination conflict appears")
    func reviewedImportStopsWhenDestinationChanges() throws {
        let fixture = try Fixture()
        let jobID = "job-reviewed-conflict"
        let source = fixture.mountURL.appendingPathComponent("IMG_REVIEWED.JPG")
        try fixture.writeFile(source, bytes: Data("source".utf8))
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let file = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        let destination = URL(fileURLWithPath: try #require(file.plannedDestinationPath))
        let originalData = Data("a different file".utf8)
        try fixture.writeFile(destination, bytes: originalData)

        #expect(throws: SDImportError.reviewedDestinationChanged) {
            try fixture.importEngine.importFiles(jobID: jobID, requiresReviewedDestinations: true)
        }
        #expect(try Data(contentsOf: destination) == originalData)
        let names = try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)
        #expect(names == [destination.lastPathComponent])
        #expect(try fixture.jobRepository.fetchJob(id: jobID)?.status == .scanned)
    }

    @Test("a reviewed import preserves completed copies when a later destination changes")
    func reviewedImportKeepsCompletedCopies() throws {
        let fixture = try Fixture()
        let jobID = "job-reviewed-partial"
        let sourceBytes = Data("source".utf8)
        let conflictBytes = Data("different destination".utf8)
        for name in ["A.JPG", "B.JPG", "C.JPG"] {
            try fixture.writeFile(fixture.mountURL.appendingPathComponent(name), bytes: sourceBytes)
        }
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let initialFiles = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        let first = try #require(initialFiles.first { $0.filename == "A.JPG" })
        let second = try #require(initialFiles.first { $0.filename == "B.JPG" })
        let excluded = try #require(initialFiles.first { $0.filename == "C.JPG" })
        try fixture.jobRepository.updateJobFileImportPlan(jobID: jobID, updates: [
            JobFilePlanUpdate(
                id: try #require(excluded.id), decision: .new,
                destinationDirectory: nil, plannedDestinationPath: nil,
                copyStatus: .skipped, error: "excluded_by_import_selection"
            )
        ])
        let firstDestination = URL(fileURLWithPath: try #require(first.plannedDestinationPath))
        let secondDestination = URL(fileURLWithPath: try #require(second.plannedDestinationPath))
        let firstID = try #require(first.id)
        var addedConflict = false

        #expect(throws: SDImportError.reviewedDestinationChanged) {
            try fixture.importEngine.importFiles(jobID: jobID, requiresReviewedDestinations: true) { _ in
                if !addedConflict, FileManager.default.fileExists(atPath: firstDestination.path) {
                    try? conflictBytes.write(to: secondDestination)
                    addedConflict = true
                }
            }
        }
        let updatedFiles = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        #expect(updatedFiles.first { $0.id == firstID }?.copyStatus == .copied)
        #expect(updatedFiles.first { $0.id == second.id }?.copyStatus == .pending)
        #expect(try fixture.jobRepository.fetchJob(id: jobID)?.status == .importedWithErrors)
        #expect(try Data(contentsOf: firstDestination) == sourceBytes)
        #expect(try Data(contentsOf: secondDestination) == conflictBytes)
        #expect(try fixture.jobRepository.needsDestinationReview(jobID: jobID))

        let suffix = secondDestination.deletingLastPathComponent().appendingPathComponent("B-copy-1.JPG")
        #expect(throws: SDImportError.reviewedDestinationChanged) {
            try fixture.importEngine.importFiles(jobID: jobID)
        }
        #expect(!FileManager.default.fileExists(atPath: suffix.path))

        let plans = ImportPlanBuilder.plansForStoredImport(files: updatedFiles)
        let byName = Dictionary(uniqueKeysWithValues: zip(updatedFiles.map(\.filename), plans))
        #expect(byName["A.JPG"]?.disposition == .copied)
        #expect(byName["B.JPG"]?.destinationPath == suffix.path)
        #expect(byName["C.JPG"]?.disposition == .excluded)
        try fixture.jobRepository.updateJobFileImportPlan(jobID: jobID, updates: plans.compactMap(\.update))
        let resumed = try fixture.importEngine.importFiles(jobID: jobID, requiresReviewedDestinations: true)
        #expect(resumed.importedFiles == 1)
        #expect(try Data(contentsOf: suffix) == sourceBytes)
        #expect(try Data(contentsOf: firstDestination) == sourceBytes)
        #expect(try Data(contentsOf: secondDestination) == conflictBytes)
        #expect(try fixture.jobRepository.needsDestinationReview(jobID: jobID) == false)
        #expect(try fixture.jobRepository.fetchJob(id: jobID)?.importedFiles == 2)
    }

    @Test("reviewing a saved job reserves other pending paths before proposing a rename")
    func storedImportReviewReservesPendingPaths() throws {
        let fixture = try Fixture()
        let jobID = "job-reviewed-pending-paths"
        let data = Data("source".utf8)
        for name in ["A.JPG", "A-copy-1.JPG"] {
            try fixture.writeFile(fixture.mountURL.appendingPathComponent(name), bytes: data)
        }
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        let first = try #require(files.first { $0.filename == "A.JPG" })
        let other = try #require(files.first { $0.filename == "A-copy-1.JPG" })
        let target = URL(fileURLWithPath: try #require(first.plannedDestinationPath))
        try fixture.writeFile(target, bytes: Data("occupied".utf8))

        let plans = ImportPlanBuilder.plansForStoredImport(files: files)
        let byName = Dictionary(uniqueKeysWithValues: zip(files.map(\.filename), plans))
        #expect(byName["A.JPG"]?.destinationPath == target.deletingLastPathComponent().appendingPathComponent("A-copy-2.JPG").path)
        #expect(byName["A-copy-1.JPG"]?.destinationPath == other.plannedDestinationPath)
    }

    @Test("planned footage backup sidecars import as flat files")
    func plannedFootageBackupSidecarsImport() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("PRIVATE/M4ROOT/CLIP/C0001.XML")
        try fixture.writeFile(source, bytes: Data("<clip>metadata</clip>".utf8))

        let summary = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-sidecar")
        )
        let scannedFiles = try fixture.jobRepository.fetchJobFiles(jobID: "job-sidecar")
        let sidecar = try #require(scannedFiles.first)
        let fileID = try #require(sidecar.id)
        let destinationURL = fixture.videosURL
            .appendingPathComponent("2024-07-15 TEST", isDirectory: true)
            .appendingPathComponent("C0001.XML", isDirectory: false)

        try fixture.jobRepository.updateJobFileImportPlan(
            jobID: "job-sidecar",
            updates: [
                JobFilePlanUpdate(
                    id: fileID,
                    decision: .new,
                    destinationDirectory: destinationURL.deletingLastPathComponent().path,
                    plannedDestinationPath: destinationURL.path,
                    copyStatus: .pending,
                    error: nil
                )
            ]
        )

        let result = try fixture.importEngine.importFiles(jobID: "job-sidecar")

        #expect(summary.unsupportedFiles == 1)
        #expect(sidecar.mediaKind == .unsupported)
        #expect(sidecar.fingerprint != nil)
        #expect(result.importedFiles == 1)
        #expect(FileManager.default.fileExists(atPath: destinationURL.path))

        let rescan = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-sidecar-rescan")
        )
        let rescannedFiles = try fixture.jobRepository.fetchJobFiles(jobID: "job-sidecar-rescan")
        #expect(rescan.knownFiles == 1)
        #expect(rescannedFiles.first?.decision == .known)
    }

    @Test("scan cancellation exits before writing a job")
    func scanCancellationExitsBeforeWritingJob() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_CANCEL.JPG")
        try fixture.writeFile(source, bytes: Data("cancel".utf8))

        do {
            _ = try fixture.scanner.scan(fixture.scanRequest(jobID: "job-cancelled-scan")) {
                true
            }
            Issue.record("Expected scan cancellation")
        } catch SDImportError.cancelled {
            #expect(try fixture.jobRepository.fetchJob(id: "job-cancelled-scan") == nil)
        }
    }

    @Test("retry imports failed file and refreshes job totals")
    func retryImportsFailedFileAndRefreshesTotals() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_RETRY.JPG")
        let bytes = Data("retry-image-bytes".utf8)
        try fixture.writeFile(source, bytes: bytes)

        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-retry")
        )
        try FileManager.default.removeItem(at: source)

        _ = try fixture.importEngine.importFiles(jobID: "job-retry")
        var maybeJob = try fixture.jobRepository.fetchJob(id: "job-retry")
        var job = try #require(maybeJob)
        #expect(job.failedFiles == 1)

        try fixture.writeFile(source, bytes: bytes)
        let retryResult = try fixture.importEngine.importFiles(jobID: "job-retry")
        let files = try fixture.jobRepository.fetchJobFiles(jobID: "job-retry")
        maybeJob = try fixture.jobRepository.fetchJob(id: "job-retry")
        job = try #require(maybeJob)

        #expect(retryResult.importedFiles == 1)
        #expect(job.importedFiles == 1)
        #expect(job.failedFiles == 0)
        #expect(job.status == .imported)
        #expect(files.first?.copyStatus == .copied)
    }

    @Test("retry preserves copied file history when another file failed")
    func retryPreservesCopiedFileHistory() throws {
        let fixture = try Fixture()
        let copiedSource = fixture.mountURL.appendingPathComponent("IMG_COPIED.JPG")
        let failedSource = fixture.mountURL.appendingPathComponent("IMG_FAILED.JPG")
        let copiedBytes = Data("copied-image-bytes".utf8)
        let failedBytes = Data("failed-image-bytes".utf8)
        try fixture.writeFile(copiedSource, bytes: copiedBytes)
        try fixture.writeFile(failedSource, bytes: failedBytes)

        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-partial-retry")
        )
        try FileManager.default.removeItem(at: failedSource)

        let firstResult = try fixture.importEngine.importFiles(jobID: "job-partial-retry")
        let filesAfterFirstImport = try fixture.jobRepository.fetchJobFiles(jobID: "job-partial-retry")
        let copiedBeforeRetry = try #require(filesAfterFirstImport.first { $0.filename == "IMG_COPIED.JPG" })
        let copiedDestinationBeforeRetry = try #require(copiedBeforeRetry.finalDestinationPath)
        let copiedCompletedAtBeforeRetry = try #require(copiedBeforeRetry.completedAt)

        #expect(firstResult.importedFiles == 1)
        #expect(firstResult.failedFiles == 1)
        #expect(copiedBeforeRetry.copyStatus == .copied)

        try fixture.writeFile(failedSource, bytes: failedBytes)
        let retryResult = try fixture.importEngine.importFiles(jobID: "job-partial-retry")
        let filesAfterRetry = try fixture.jobRepository.fetchJobFiles(jobID: "job-partial-retry")
        let copiedAfterRetry = try #require(filesAfterRetry.first { $0.filename == "IMG_COPIED.JPG" })
        let failedAfterRetry = try #require(filesAfterRetry.first { $0.filename == "IMG_FAILED.JPG" })
        let receiptTotals = ImportReceiptTotals(files: filesAfterRetry)
        let maybeJob = try fixture.jobRepository.fetchJob(id: "job-partial-retry")
        let job = try #require(maybeJob)

        #expect(retryResult.importedFiles == 1)
        #expect(copiedAfterRetry.copyStatus == .copied)
        #expect(copiedAfterRetry.finalDestinationPath == copiedDestinationBeforeRetry)
        #expect(copiedAfterRetry.completedAt == copiedCompletedAtBeforeRetry)
        #expect(failedAfterRetry.copyStatus == .copied)
        #expect(receiptTotals.copiedFiles == 2)
        #expect(receiptTotals.copiedBytes == Int64(copiedBytes.count + failedBytes.count))
        #expect(receiptTotals.failedFiles == 0)
        #expect(job.importedFiles == 2)
        #expect(job.failedFiles == 0)
        #expect(job.status == .imported)
    }

    @Test("cancel during copy removes active part file and keeps file retryable")
    func cancelDuringCopyRemovesPartFile() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_CANCEL.JPG")
        try fixture.writeFile(source, bytes: Data(repeating: 3, count: 3 * 1024 * 1024))

        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-cancel")
        )

        var shouldCancel = false
        do {
            _ = try fixture.importEngine.importFiles(
                jobID: "job-cancel",
                onProgress: { progress in
                    if progress.processedBytes > 0 {
                        shouldCancel = true
                    }
                },
                shouldCancel: {
                    shouldCancel
                }
            )
            Issue.record("import should have been cancelled")
        } catch SDImportError.cancelled {
        }

        let files = try fixture.jobRepository.fetchJobFiles(jobID: "job-cancel")
        let file = try #require(files.first)
        let maybeJob = try fixture.jobRepository.fetchJob(id: "job-cancel")
        let job = try #require(maybeJob)
        let partPath = try #require(file.plannedDestinationPath) + ".part"

        #expect(job.status == .cancelled)
        #expect(file.copyStatus == .pending)
        #expect(FileManager.default.fileExists(atPath: partPath) == false)
    }

    @Test("receipt totals remain cumulative after cancelling between files and retrying")
    func retryAfterPartialCancellationHasCumulativeReceiptTotals() throws {
        let fixture = try Fixture()
        let firstSource = fixture.mountURL.appendingPathComponent("A_FIRST.JPG")
        let secondSource = fixture.mountURL.appendingPathComponent("B_SECOND.JPG")
        let firstBytes = Data(repeating: 1, count: 2 * 1024 * 1024)
        let secondBytes = Data(repeating: 2, count: 2 * 1024 * 1024)
        try fixture.writeFile(firstSource, bytes: firstBytes)
        try fixture.writeFile(secondSource, bytes: secondBytes)

        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-partial-cancel-retry")
        )

        var shouldCancel = false
        do {
            _ = try fixture.importEngine.importFiles(
                jobID: "job-partial-cancel-retry",
                onProgress: { progress in
                    if progress.doneFiles == 1 {
                        shouldCancel = true
                    }
                },
                shouldCancel: {
                    shouldCancel
                }
            )
            Issue.record("import should have been cancelled after its first file")
        } catch SDImportError.cancelled {
        }

        let filesAfterCancellation = try fixture.jobRepository.fetchJobFiles(
            jobID: "job-partial-cancel-retry"
        )
        #expect(filesAfterCancellation.filter { $0.copyStatus == .copied }.count == 1)
        #expect(filesAfterCancellation.filter { $0.copyStatus == .pending }.count == 1)

        let retryResult = try fixture.importEngine.importFiles(
            jobID: "job-partial-cancel-retry"
        )
        let filesAfterRetry = try fixture.jobRepository.fetchJobFiles(
            jobID: "job-partial-cancel-retry"
        )
        let receiptTotals = ImportReceiptTotals(files: filesAfterRetry)

        #expect(retryResult.importedFiles == 1)
        #expect(receiptTotals.copiedFiles == 2)
        #expect(receiptTotals.copiedBytes == Int64(firstBytes.count + secondBytes.count))
        #expect(receiptTotals.skippedFiles == 0)
        #expect(receiptTotals.failedFiles == 0)
        #expect(
            filesAfterRetry.allSatisfy { file in
                guard let destination = file.plannedDestinationPath else {
                    return false
                }
                return FileManager.default.fileExists(atPath: destination + ".part") == false
            }
        )
    }

    @Test("a completed cancellable file needs review if its acceptance transaction did not commit",
          arguments: [false, true])
    func recoversUncommittedCancellablePublication(reviewedRename: Bool) throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let first = fixture.mountURL.appendingPathComponent("A.MOV")
        let second = fixture.mountURL.appendingPathComponent("B.MOV")
        let original = Data("second movie".utf8)
        try fixture.writeFile(first, bytes: Data("previously accepted".utf8))
        try fixture.writeFile(second, bytes: original)
        let jobID = "interrupted-before-acceptance"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID, portableReceiptsEnabled: true))
        let files = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        let reviewed = ReviewedImportDestinations(plans: ImportPlanBuilder.plansForStoredImport(files: files))
        let importer = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            copyEngine: CopyEngine(canRenameExclusively: { _ in reviewedRename }),
            portableReceiptsEnabled: true, reviewedDestinations: reviewedRename ? reviewed : nil
        )
        try fixture.pool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_second_commit BEFORE INSERT ON items
                WHEN NEW.first_source_path GLOB '*/B.MOV'
                BEGIN SELECT RAISE(ABORT, 'interrupted before acceptance'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try importer.importFiles(jobID: jobID, requiresReviewedDestinations: true)
        }
        let attempt = try #require(try fixture.jobRepository.copyAttempts(jobID: jobID).first)
        #expect(attempt.acceptedOnRename != true)
        #expect((attempt.reservedDestination == nil) == reviewedRename)
        #expect(try CopyEngine.publishedFileMatches(attempt))
        try fixture.pool.write { try $0.execute(sql: "DROP TRIGGER interrupt_second_commit") }

        let pool = try DatabasePool(path: fixture.pool.path)
        let jobs = JobRepository(pool: pool)
        let recovery = RecoveryService(jobRepository: jobs, portableReceiptsEnabled: true)
        #expect(try recovery.recoverInterruptedImports().recoveredJobs == 1)
        #expect(try recovery.recoverInterruptedImports().recoveredJobs == 0)
        let recovered = try jobs.fetchJobFiles(jobID: jobID)
        #expect(recovered.first { $0.filename == first.lastPathComponent }?.copyStatus == .copied)
        #expect(try jobs.fetchJob(id: jobID)?.importedFiles == 1)
        let retained = try #require(recovered.first { $0.id == attempt.fileID })
        #expect(retained.copyStatus == .failed)
        #expect(retained.error == SDImportError.unconfirmedCopyAt(attempt.destination).localizedDescription)
        #expect(try Data(contentsOf: attempt.destination) == original)
        #expect(try jobs.isUnverifiedDestination(attempt.destination))
        #expect(try !DedupeRepository(pool: pool).contains(attempt.fingerprint))
        let ledger = try PortableImportReceiptLedger(sourceRootURL: fixture.mountURL).load()
        let receipt = try #require(attempt.portableReceipt)
        #expect(!ledger.fingerprints.contains(PortableImportReceiptLedger.portableFingerprint(for: receipt.fileIdentity)))
        let rescan = try fixture.scanner.scan(fixture.scanRequest(jobID: "rescan-after-interruption", portableReceiptsEnabled: true))
        #expect(rescan.knownFiles == 1)
        #expect(rescan.conflictFiles == 1)
    }

    @Test("a non-cancellable atomic rename remains recoverable after its database commit fails")
    func recoverAfterPublicationBeforeDatabaseCommit() throws {
        let fixture = try Fixture()
        let bytes = Data("already published".utf8)
        let source = fixture.mountURL.appendingPathComponent("IMG_PUBLISHED.JPG")
        try fixture.writeFile(source, bytes: bytes)
        let jobID = "job-published"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID, portableReceiptsEnabled: true))
        let importer = ImportEngine(
            jobRepository: fixture.jobRepository, dedupeRepository: fixture.dedupeRepository,
            portableReceiptsEnabled: true
        )
        try fixture.pool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER force_dedupe_failure BEFORE INSERT ON items
                BEGIN SELECT RAISE(ABORT, 'injected commit failure'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try importer.importFiles(jobID: jobID)
        }
        let attempts = try fixture.jobRepository.copyAttempts(jobID: jobID)
        let attempt = try #require(attempts.first)
        #expect(try Data(contentsOf: attempt.destination) == bytes)
        #expect(try fixture.jobRepository.fetchJobFiles(jobID: jobID).first?.copyStatus == .pending)
        #expect(try fixture.dedupeRepository.contains(attempt.fingerprint) == false)

        try fixture.pool.write { db in
            try db.execute(sql: "DROP TRIGGER force_dedupe_failure")
        }
        let recovery = RecoveryService(jobRepository: fixture.jobRepository, portableReceiptsEnabled: true)
        try recovery.recoverInterruptedImport(jobID: jobID)
        try recovery.recoverInterruptedImport(jobID: jobID)
        #expect(try recovery.recoverInterruptedImports().recoveredJobs == 0)
        #expect(try fixture.jobRepository.copyAttempts(jobID: jobID).isEmpty)
        #expect(try fixture.jobRepository.fetchJob(id: jobID)?.status == .imported)
        let recovered = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        #expect(recovered.copyStatus == .copied)
        #expect(recovered.finalDestinationPath == attempt.destinationPath)
        #expect(try fixture.dedupeRepository.contains(attempt.fingerprint))
        let receipt = try #require(attempt.portableReceipt)
        let ledger = try PortableImportReceiptLedger(sourceRootURL: fixture.mountURL).load()
        #expect(ledger.fingerprints.contains(PortableImportReceiptLedger.portableFingerprint(for: receipt.fileIdentity)))
        let reportPath = try #require(fixture.jobRepository.fetchJob(id: jobID)?.summaryJSONPath)
        let report = try ImportReportLoader().loadJSON(from: URL(fileURLWithPath: reportPath))
        #expect(report.files.first?.copyStatus == .copied)

        try fixture.writeFile(
            fixture.mountURL.appendingPathComponent("IMG_NEW.JPG"), bytes: Data("new source file".utf8)
        )
        let freshScan = try fixture.scanner.scan(fixture.scanRequest(jobID: "job-rescan"))
        #expect(freshScan.knownFiles == 1)
        #expect(freshScan.newFiles == 1)
        #expect(try fixture.jobRepository.fetchJob(id: jobID)?.status == .imported)
    }

    @Test("recovery respects a live job lock and keeps inaccessible attempts", arguments: [false, true])
    func recoverInterruptedAttemptAfterDestinationIsAvailable(reviewed: Bool) throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_STAGED.JPG")
        let bytes = Data("staged".utf8)
        try fixture.writeFile(source, bytes: bytes)
        let jobID = "job-staging"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let file = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        var attempt = ImportCopyAttempt(
            id: UUID(), fileID: try #require(file.id), jobID: jobID, sourcePath: source.path,
            destinationPath: try #require(file.plannedDestinationPath),
            fingerprint: .compute(size: file.size, modificationDateString: file.modificationDateString)
        )
        let parent = attempt.destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try fixture.jobRepository.updateJobStatus(id: jobID, status: .importing)
        attempt.destinationDirectory = ImportCopyDirectoryIdentity(at: parent)
        attempt.requiresDestinationReview = reviewed
        try fixture.jobRepository.beginCopyAttempt(attempt)
        try bytes.write(to: attempt.staging)
        attempt.stagingIdentity = ImportCopyFileIdentity(try #require(try CopyEngine.fileInfo(at: attempt.staging)))
        try fixture.jobRepository.markCopyStaged(attempt)
        let recovery = RecoveryService(jobRepository: fixture.jobRepository)
        let checked = try fixture.jobRepository.withImportLock(jobID: jobID) { () throws -> Bool in
            let active = try recovery.recoverInterruptedImports()
            #expect(active.recoveredJobs == 0)
            #expect(FileManager.default.fileExists(atPath: attempt.staging.path))
            return true
        }
        #expect(checked == true)

        let offline = fixture.rootURL.appendingPathComponent("offline-destination")
        try FileManager.default.moveItem(at: parent, to: offline)
        #expect(try recovery.recoverInterruptedImports().removedPartFiles == 0)
        #expect(try fixture.jobRepository.copyAttempts(jobID: jobID).count == 1)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        #expect(try recovery.recoverInterruptedImports().removedPartFiles == 0)
        #expect(try fixture.jobRepository.copyAttempts(jobID: jobID).count == 1)
        try FileManager.default.removeItem(at: parent)
        try FileManager.default.moveItem(at: offline, to: parent)
        let unrelated = Data("unrelated arrival".utf8)
        #expect(try recovery.recoverInterruptedImports().removedPartFiles == 1)
        try unrelated.write(to: attempt.destination)
        #expect(try fixture.jobRepository.copyAttempts(jobID: jobID).isEmpty)
        #expect(try fixture.jobRepository.needsDestinationReview(jobID: jobID) == reviewed)
        #expect(try Data(contentsOf: attempt.destination) == unrelated)
        if reviewed {
            #expect(throws: SDImportError.reviewedDestinationChanged) {
                try fixture.importEngine.importFiles(jobID: jobID)
            }
        } else {
            #expect(try fixture.importEngine.importFiles(jobID: jobID).importedFiles == 1)
            #expect(try Data(contentsOf: attempt.destination) == unrelated)
        }
    }

    @Test("partial exclusive recovery preserves final files and plans a new path", arguments: [false, true])
    func recoverInterruptedExclusiveCreate(edited: Bool) throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_EXCLUSIVE.JPG")
        let bytes = Data("source bytes".utf8)
        try fixture.writeFile(source, bytes: bytes)
        let jobID = "job-exclusive-create"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let file = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        var attempt = ImportCopyAttempt(
            id: UUID(), fileID: try #require(file.id), jobID: jobID, sourcePath: source.path,
            destinationPath: try #require(file.plannedDestinationPath),
            fingerprint: .compute(size: file.size, modificationDateString: file.modificationDateString)
        )
        try FileManager.default.createDirectory(
            at: attempt.destination.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try fixture.jobRepository.updateJobStatus(id: jobID, status: .importing)
        attempt.destinationDirectory = ImportCopyDirectoryIdentity(at: attempt.destination.deletingLastPathComponent())
        attempt.directCopyDigest = try CopyEngine.readDigest(at: source)
        try fixture.jobRepository.beginCopyAttempt(attempt)
        let partial = Data((edited ? "USER" : "sour").utf8)
        try partial.write(to: attempt.destination)
        attempt.reservedDestination = ImportCopyFileIdentity(try #require(try CopyEngine.fileInfo(at: attempt.destination)))
        try fixture.jobRepository.markCopyStaged(attempt)

        let recovery = RecoveryService(jobRepository: fixture.jobRepository)
        #expect(try recovery.recoverInterruptedImports().recoveredJobs == 1)
        let files = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        #expect(files.first?.copyStatus == .failed)
        #expect(files.first?.error == SDImportError.unconfirmedCopyAt(attempt.destination).localizedDescription)
        #expect(try Data(contentsOf: attempt.destination) == partial)
        #expect(try !fixture.jobRepository.hasUnresolvedCopies(jobID: jobID))
        let plans = ImportPlanBuilder.plansForStoredImport(files: files)
        try fixture.jobRepository.updateJobFileImportPlan(jobID: jobID, updates: plans.compactMap(\.update))
        #expect(try fixture.importEngine.importFiles(jobID: jobID, requiresReviewedDestinations: true).importedFiles == 1)
        #expect(try Data(contentsOf: attempt.destination) == partial)
        let copiedPath = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first?.finalDestinationPath)
        #expect(copiedPath != attempt.destinationPath)
        #expect(try Data(contentsOf: URL(fileURLWithPath: copiedPath)) == bytes)
    }

    enum RecoveryCheckpoint: CaseIterable {
        case published, recordedRollback, legacyEmptyFolder, legacyClaimedFile, legacyRemovedFile, symlinkInsteadOfFolder
        case legacyWithoutDirectoryIdentity
        case inaccessibleClaimedFile, inaccessibleRemovedFile
        case inaccessibleParentOfClaimedFile, inaccessibleAncestorOfClaimedFile
    }

    @Test("recovery honors both journaled cancellation and the older recovery directory",
          arguments: RecoveryCheckpoint.allCases)
    func recoversInterruptedCancellationClaim(_ checkpoint: RecoveryCheckpoint) throws {
        try checkInterruptedCancellationClaim(checkpoint)
    }

    @Test("denied access blocks a rescan even when the journal has no cancellation flag",
          arguments: [RecoveryCheckpoint.legacyEmptyFolder, .legacyClaimedFile, .legacyWithoutDirectoryIdentity, .published])
    func blocksRescanWithUnflaggedJournal(_ checkpoint: RecoveryCheckpoint) throws {
        try checkInterruptedCancellationClaim(checkpoint, restriction: .ancestorSearch)
    }

    @Test("recovery blocks a rescan when the destination allows traversal but denies reading its attributes")
    func blocksRescanWithDeniedDirectoryMetadata() throws {
        try checkInterruptedCancellationClaim(.published, restriction: .destinationMetadata)
    }

    @Test("denied file attributes do not trigger a grant for an accessible folder",
          arguments: [RecoveryCheckpoint.published, .legacyWithoutDirectoryIdentity])
    func fileMetadataDenialKeepsFolderAccessible(_ checkpoint: RecoveryCheckpoint) throws {
        try checkInterruptedCancellationClaim(checkpoint, restriction: .fileMetadata)
    }

    @Test("recovery identifies the retained file when its folder is accessible but its attributes are denied")
    func blocksRescanWithDeniedRetainedFileMetadata() throws {
        try checkInterruptedCancellationClaim(.legacyClaimedFile, restriction: .claimedFileMetadata)
    }

    private enum RecoveryDirectoryRestriction {
        case ancestorSearch, destinationMetadata, fileMetadata, claimedFileMetadata
    }

    private func checkInterruptedCancellationClaim(
        _ checkpoint: RecoveryCheckpoint, restriction: RecoveryDirectoryRestriction? = nil
    ) throws {
        let fixture = try Fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: fixture.rootURL) }
        let source = fixture.mountURL.appendingPathComponent("CLIP.MOV")
        let original = Data("camera recording".utf8)
        let displaced = Data("another writer's recording".utf8)
        try fixture.writeFile(source, bytes: original)
        let jobID = "interrupted-cancellation-claim"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let file = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        var attempt = ImportCopyAttempt(
            id: UUID(), fileID: try #require(file.id), jobID: jobID, sourcePath: source.path,
            destinationPath: try #require(file.plannedDestinationPath),
            fingerprint: .compute(size: file.size, modificationDateString: file.modificationDateString,
                                  identityHint: file.relativePath ?? file.filename)
        )
        let directory = attempt.destination.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if checkpoint != .legacyWithoutDirectoryIdentity {
            attempt.destinationDirectory = try #require(ImportCopyDirectoryIdentity(at: directory))
        }
        attempt.directCopyDigest = try CopyEngine.readDigest(at: source)
        try fixture.jobRepository.updateJobStatus(id: jobID, status: .importing)
        try fixture.jobRepository.beginCopyAttempt(attempt)
        let staged = try CopyEngine().stageFile(
            from: source, to: attempt.destination, expectedSize: file.size, modificationDate: nil,
            onChunk: nil, shouldCancel: { false }
        )
        attempt.staged = staged
        attempt.reservedDestination = staged.identity
        switch checkpoint {
        case .recordedRollback, .inaccessibleClaimedFile, .inaccessibleParentOfClaimedFile, .inaccessibleAncestorOfClaimedFile:
            attempt.rollbackRequested = true
        default:
            break
        }
        try fixture.jobRepository.markCopyStaged(attempt)

        let claimed = attempt.claimedDestination
        let recoveryFolder = claimed.deletingLastPathComponent()
        let removedFile = checkpoint == .legacyRemovedFile || checkpoint == .inaccessibleRemovedFile
        var claimedFile = false
        switch checkpoint {
        case .legacyEmptyFolder, .legacyRemovedFile, .inaccessibleRemovedFile:
            // A crash on either side of claim/removal can leave this empty directory.
            try fm.createDirectory(at: recoveryFolder, withIntermediateDirectories: false)
            if removedFile { try fm.removeItem(at: attempt.destination) }
        case .legacyClaimedFile, .inaccessibleClaimedFile, .inaccessibleParentOfClaimedFile, .inaccessibleAncestorOfClaimedFile:
            claimedFile = true
            let saved = directory.appendingPathComponent("saved.mov")
            try fm.moveItem(at: attempt.destination, to: saved)
            try displaced.write(to: attempt.destination)
            try fm.createDirectory(at: recoveryFolder, withIntermediateDirectories: false)
            try fm.moveItem(at: attempt.destination, to: claimed)
            try fm.moveItem(at: saved, to: attempt.destination)
        case .symlinkInsteadOfFolder:
            try fm.createSymbolicLink(at: recoveryFolder, withDestinationURL: fixture.mountURL)
        case .published, .recordedRollback, .legacyWithoutDirectoryIdentity:
            break
        }
        if !removedFile { #expect(try CopyEngine.publishedFileMatches(attempt)) }

        let observer = CancellationJournalObserver()
        if checkpoint == .legacyEmptyFolder { fixture.pool.add(transactionObserver: observer) }
        let recovery = RecoveryService(jobRepository: fixture.jobRepository)
        if restriction == .claimedFileMetadata {
            try setDeniedAccess("readattr", under: claimed)
            defer { try? setDeniedAccess(nil, under: claimed) }
            try #require(access(recoveryFolder.path, X_OK) == 0)
            try #require(try fm.contentsOfDirectory(atPath: recoveryFolder.path).contains(claimed.lastPathComponent))
            var info = stat()
            let statResult = stat(claimed.path, &info)
            let statError = errno
            try #require(statResult == -1 && statError == EACCES)

            let warning = SDImportError.recoveryFileUnavailable(claimed)
            let summary = try recovery.recoverInterruptedImports()
            #expect(summary.recoveredJobs == 0)
            #expect(summary.inaccessibleRecoveryFolder == nil)
            #expect(summary.accessError == warning)
            #expect(throws: warning) { try recovery.recoverInterruptedImport(jobID: jobID) }
            #expect(throws: warning) { try fixture.importEngine.importFiles(jobID: jobID) }
            let pending = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
            #expect(pending.copyStatus == .pending)
            #expect(pending.error == warning.localizedDescription)
            #expect(try fixture.jobRepository.copyAttempts(jobID: jobID).first?.id == attempt.id)
            #expect(try !fixture.dedupeRepository.contains(attempt.fingerprint))
            let markdownPath = try #require(fixture.jobRepository.fetchJob(id: jobID)?.summaryMarkdownPath)
            #expect(try String(contentsOfFile: markdownPath, encoding: .utf8).contains(warning.localizedDescription))
        }
        if restriction == .fileMetadata {
            try setDeniedAccess("readattr", under: attempt.destination)
            defer { try? setDeniedAccess(nil, under: attempt.destination) }
            var info = stat()
            let statResult = stat(attempt.destination.path, &info)
            let statError = errno
            try #require(statResult == -1 && statError == EACCES)
            try #require(ImportCopyDirectoryIdentity(at: directory) != nil)
            #expect(try recovery.recoverInterruptedImports().inaccessibleRecoveryFolder == nil)
            try recovery.recoverInterruptedImport(jobID: jobID)
            #expect(try fixture.jobRepository.copyAttempts(jobID: jobID).first?.id == attempt.id)
        }
        let restrictedFolder: URL? = switch checkpoint {
        case .inaccessibleClaimedFile, .inaccessibleRemovedFile: recoveryFolder
        case .inaccessibleParentOfClaimedFile: directory
        case .inaccessibleAncestorOfClaimedFile: directory.deletingLastPathComponent()
        default:
            switch restriction {
            case .ancestorSearch: directory.deletingLastPathComponent()
            case .destinationMetadata: directory
            case .fileMetadata, .claimedFileMetadata, nil: nil
            }
        }
        if let restrictedFolder {
            let rescanID = "rescan-after-restoring-access"
            func rescan() throws {
                try recovery.recoverInterruptedImport(jobID: jobID)
                _ = try fixture.scanner.scan(fixture.scanRequest(jobID: rescanID))
            }
            do {
                if restriction == .destinationMetadata {
                    try setDeniedAccess("readattr", under: restrictedFolder)
                } else {
                    try #require(chmod(restrictedFolder.path, 0o600) == 0)
                }
                defer {
                    if restriction == .destinationMetadata {
                        try? setDeniedAccess(nil, under: restrictedFolder)
                    } else {
                        _ = chmod(restrictedFolder.path, 0o700)
                    }
                }
                if restriction == .destinationMetadata {
                    var info = stat()
                    try #require(access(restrictedFolder.path, X_OK) == 0)
                    let statResult = stat(restrictedFolder.path, &info)
                    let statError = errno
                    try #require(statResult == -1)
                    try #require(statError == EACCES)
                }
                let warning = SDImportError.recoveryFolderUnavailable(restrictedFolder)
                for _ in 0..<2 {
                    let result = try recovery.recoverInterruptedImports()
                    #expect(result.recoveredJobs == 0)
                    #expect(result.inaccessibleRecoveryFolder == restrictedFolder)
                    let pending = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
                    #expect(pending.copyStatus == .pending)
                    #expect(pending.error == warning.localizedDescription)
                    #expect(try fixture.jobRepository.copyAttempts(jobID: jobID).first?.id == attempt.id)
                    #expect(try !fixture.dedupeRepository.contains(attempt.fingerprint))
                }
                #expect(throws: warning) { try fixture.importEngine.importFiles(jobID: jobID) }
                #expect(throws: warning) { try rescan() }
                #expect(try fixture.jobRepository.fetchJob(id: rescanID) == nil)
                let path = try #require(fixture.jobRepository.fetchJob(id: jobID)?.summaryMarkdownPath)
                let markdown = try String(contentsOfFile: path, encoding: .utf8)
                #expect(markdown.contains(warning.localizedDescription))
                #expect(markdown.contains("- failed: `0`"))
            }
            try rescan()
            #expect(try fixture.jobRepository.fetchJob(id: rescanID) != nil)
        } else {
            #expect(try recovery.recoverInterruptedImports().recoveredJobs == 1)
        }
        if checkpoint == .legacyEmptyFolder {
            #expect(observer.recoveryFolderExistedAtRollbackCommit)
            #expect(observer.visibleBytesAtRollbackCommit == original.count)
        }
        #expect(try fixture.jobRepository.copyAttempts(jobID: jobID).isEmpty)
        #expect(try recovery.recoverInterruptedImports().recoveredJobs == 0)
        let recovered = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        #expect(try !fixture.dedupeRepository.contains(attempt.fingerprint))
        if removedFile {
            #expect(!fm.fileExists(atPath: recoveryFolder.path))
            #expect(recovered.copyStatus == .pending)
            #expect(recovered.error == "interrupted import")
            #expect(try fixture.importEngine.importFiles(jobID: jobID).importedFiles == 1)
            return
        }
        #expect(recovered.copyStatus == .failed)
        let warning: SDImportError
        if claimedFile {
            warning = .copyPreservedAt(claimed)
        } else if checkpoint == .published || checkpoint == .symlinkInsteadOfFolder || checkpoint == .legacyWithoutDirectoryIdentity {
            warning = .unconfirmedCopyAt(attempt.destination)
        } else {
            warning = .partialCopyMayRemain(attempt.destination)
        }
        #expect(recovered.error == warning.localizedDescription)
        #expect(try fixture.jobRepository.needsDestinationReview(jobID: jobID))
        #expect(try fixture.jobRepository.isUnverifiedDestination(attempt.destination))
        if claimedFile {
            #expect(try Data(contentsOf: claimed) == displaced)
        } else if checkpoint == .symlinkInsteadOfFolder {
            #expect(try fm.destinationOfSymbolicLink(atPath: recoveryFolder.path) == fixture.mountURL.path)
            #expect(try Data(contentsOf: source) == original)
        } else {
            #expect(!fm.fileExists(atPath: recoveryFolder.path))
        }
        #expect(try Data(contentsOf: attempt.destination) == original)
    }

    @Test("recovery preserves an edited exclusive destination even if it owns the original inode")
    func recoveryPreservesEditedExclusiveDestination() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_EDITED.JPG")
        try fixture.writeFile(source, bytes: Data("original shot".utf8))
        let jobID = "job-edited-copy"
        _ = try fixture.scanner.scan(fixture.scanRequest(jobID: jobID))
        let file = try #require(fixture.jobRepository.fetchJobFiles(jobID: jobID).first)
        var attempt = ImportCopyAttempt(
            id: UUID(), fileID: try #require(file.id), jobID: jobID, sourcePath: source.path,
            destinationPath: try #require(file.plannedDestinationPath),
            fingerprint: .compute(size: file.size, modificationDateString: file.modificationDateString),
            requiresDestinationReview: true
        )
        let directory = attempt.destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        attempt.destinationDirectory = ImportCopyDirectoryIdentity(at: directory)
        try fixture.jobRepository.updateJobStatus(id: jobID, status: .importing)
        try fixture.jobRepository.beginCopyAttempt(attempt)
        let staged = try CopyEngine().stageFile(
            from: source, to: attempt.destination, expectedSize: file.size,
            modificationDate: nil, onChunk: nil, shouldCancel: { false }
        )
        attempt.staged = staged
        attempt.reservedDestination = staged.identity
        try fixture.jobRepository.markCopyStaged(attempt)
        let edited = Data(repeating: 0x41, count: Int(file.size))
        let output = try FileHandle(forWritingTo: attempt.destination)
        try output.write(contentsOf: edited)
        try output.close()
        // Preserve size and mtime so only persisted negative verification can distinguish it.
        try FileManager.default.setAttributes(
            [.modificationDate: try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                ?? Date(timeIntervalSince1970: 1_700_000_000)],
            ofItemAtPath: attempt.destinationPath
        )

        for scanID in ["job-unresolved-scan", "job-recovered-scan"] {
            if scanID == "job-recovered-scan" {
                let recovery = RecoveryService(jobRepository: fixture.jobRepository)
                #expect(try recovery.recoverInterruptedImports().recoveredJobs == 1)
            }
            let summary = try fixture.scanner.scan(fixture.scanRequest(jobID: scanID))
            #expect(summary.knownFiles == 0)
            #expect(summary.conflictFiles == 1)
        }
        #expect(try fixture.jobRepository.needsDestinationReview(jobID: jobID))
        #expect(try Data(contentsOf: attempt.destination) == edited)
        let files = try fixture.jobRepository.fetchJobFiles(jobID: jobID)
        let plans = ImportPlanBuilder.plansForStoredImport(files: files)
        let alternate = try #require(plans.first?.destinationPath)
        #expect(alternate != attempt.destinationPath)
        let copied = try fixture.importEngine.importFiles(
            preparing: {
                try fixture.jobRepository.updateJobFileImportPlan(jobID: jobID, updates: plans.compactMap(\.update))
            },
            jobID: jobID, requiresReviewedDestinations: true
        )
        #expect(copied.importedFiles == 1)
        #expect(try Data(contentsOf: attempt.destination) == edited)
        #expect(try Data(contentsOf: URL(fileURLWithPath: alternate)) == Data("original shot".utf8))
    }

    @Test("recovery marks an interrupted job failed and preserves unowned part paths")
    func recoveryMarksInterruptedImportFailed() throws {
        let fixture = try Fixture()
        let source = fixture.mountURL.appendingPathComponent("IMG_RECOVER.JPG")
        try fixture.writeFile(source, bytes: Data("recover-image-bytes".utf8))

        _ = try fixture.scanner.scan(
            fixture.scanRequest(jobID: "job-recover")
        )
        let scannedFiles = try fixture.jobRepository.fetchJobFiles(jobID: "job-recover")
        let file = try #require(scannedFiles.first)
        let plannedPath = try #require(file.plannedDestinationPath)
        let partURL = URL(fileURLWithPath: plannedPath + ".part")
        try FileManager.default.createDirectory(
            at: partURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: partURL, withIntermediateDirectories: false)
        let unrelated = partURL.appendingPathComponent("unrelated.txt")
        try Data("preserved".utf8).write(to: unrelated)
        try fixture.jobRepository.updateJobStatus(
            id: "job-recover",
            status: .importing,
            startedAt: Date()
        )

        let summary = try RecoveryService(jobRepository: fixture.jobRepository)
            .recoverInterruptedImports()
        let maybeRecoveredJob = try fixture.jobRepository.fetchJob(id: "job-recover")
        let recoveredJob = try #require(maybeRecoveredJob)
        let recoveredFiles = try fixture.jobRepository.fetchJobFiles(jobID: "job-recover")
        let recoveredFile = try #require(recoveredFiles.first)

        #expect(summary.recoveredJobs == 1)
        #expect(summary.removedPartFiles == 0)
        #expect(try Data(contentsOf: unrelated) == Data("preserved".utf8))
        #expect(recoveredJob.status == .failed)
        #expect(recoveredFile.copyStatus == .pending)
        #expect(recoveredFile.error == "interrupted import")
    }
}

private final class CancellationJournalObserver: TransactionObserver {
    private(set) var visibleBytesAtRollbackCommit: Int?
    private(set) var recoveryFolderExistedAtRollbackCommit = false

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
        eventKind.tableName == "import_copy_attempts"
    }

    func databaseDidChange(with event: DatabaseEvent) {}
    func databaseDidRollback(_ db: Database) {}

    func databaseDidCommit(_ db: Database) {
        guard visibleBytesAtRollbackCommit == nil,
              let data = try? Data.fetchOne(db, sql: "SELECT attempt_json FROM import_copy_attempts"),
              let attempt = try? JSONDecoder().decode(ImportCopyAttempt.self, from: data),
              attempt.rollbackRequested == true else { return }
        let attributes = try? FileManager.default.attributesOfItem(atPath: attempt.destinationPath)
        visibleBytesAtRollbackCommit = (attributes?[.size] as? NSNumber)?.intValue
        recoveryFolderExistedAtRollbackCommit = FileManager.default.fileExists(
            atPath: attempt.claimedDestination.deletingLastPathComponent().path
        )
    }
}

private final class CancelReimportOnFirstWrite: TransactionObserver {
    let cancellation: ReimportSelectionCancellation

    init(cancellation: ReimportSelectionCancellation) {
        self.cancellation = cancellation
    }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { eventKind.tableName == "job_files" }
    func databaseDidChange(with event: DatabaseEvent) { _ = cancellation.cancel() }
    func databaseDidCommit(_ db: Database) {}
    func databaseDidRollback(_ db: Database) {}
}

private struct Fixture {
    let rootURL: URL
    let mountURL: URL
    let photosURL: URL
    let videosURL: URL
    let reportsURL: URL
    let pool: DatabasePool
    let jobRepository: JobRepository
    let dedupeRepository: DedupeRepository
    let scanner: MediaScanner
    let importEngine: ImportEngine

    init() throws {
        rootURL = try temporaryDirectory()
        mountURL = rootURL.appendingPathComponent("mount", isDirectory: true)
        photosURL = rootURL.appendingPathComponent("photos", isDirectory: true)
        videosURL = rootURL.appendingPathComponent("videos", isDirectory: true)
        reportsURL = rootURL.appendingPathComponent("reports", isDirectory: true)

        try FileManager.default.createDirectory(at: mountURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: photosURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: videosURL, withIntermediateDirectories: true)

        pool = try migratedPool()
        jobRepository = JobRepository(pool: pool)
        dedupeRepository = DedupeRepository(pool: pool)
        scanner = MediaScanner(
            captureDateReader: FixedCaptureDateReader(fixedDate: "2024-07-15"),
            jobRepository: jobRepository,
            dedupeRepository: dedupeRepository
        )
        importEngine = ImportEngine(
            jobRepository: jobRepository,
            dedupeRepository: dedupeRepository
        )
    }

    func scanRequest(jobID: String, portableReceiptsEnabled: Bool = false) -> ScanRequest {
        ScanRequest(
            mountURL: mountURL,
            volumeName: "CARD",
            location: "TEST",
            roots: DestinationRoots(photosURL: photosURL, videosURL: videosURL),
            reportsDirectoryURL: reportsURL,
            jobID: jobID,
            portableReceiptsEnabled: portableReceiptsEnabled
        )
    }

    func writeFile(_ url: URL, bytes: Data) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try bytes.write(to: url)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
}

private struct FixedCaptureDateReader: CaptureDateReading {
    let fixedDate: String

    func captureDate(
        for fileURL: URL,
        mediaKind: MediaKind,
        attributes: FileAttributes
    ) -> String {
        fixedDate
    }
}
