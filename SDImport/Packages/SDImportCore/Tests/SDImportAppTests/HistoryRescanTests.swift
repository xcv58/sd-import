import Foundation
import SDImportCommerce
@testable import SDImportCore
import Testing

@testable import SDImportApp

@MainActor
struct HistoryRescanTests {
    @Test("a blocked History rescan refreshes its file warnings and respects the current selection",
          arguments: [false, true])
    func blockedRescanUpdatesHistory(changeSelection: Bool) async throws {
        try await withBlockedRescan(deniedFileCount: 1) { model, jobs, jobID, otherID, folders in
            if changeSelection {
                model.refreshHistory()
                model.openImportInHistory(jobID: otherID)
            }
            try await wait { !model.isWorking && !model.isHistoryLoading && !model.isHistoryDetailLoading }
            model.selectPanel(.history)

            let warning = SDImportError.recoveryFolderUnavailable(folders[0])
            #expect(model.statusMessage.contains(folders[0].path))
            let stored = try jobs.fetchJobFiles(jobID: jobID)
            #expect(stored.count == 2)
            #expect(stored.first?.error == warning.localizedDescription)
            let selectedID = changeSelection ? otherID : jobID
            #expect(model.selectedJobID == selectedID)
            #expect(model.selectedJobFiles == (try jobs.fetchJobFiles(jobID: selectedID)))
        }
    }

    @Test("Retry clears a wrong-folder warning and shows a retained file that still needs access",
          arguments: [false, true])
    func retryAfterSelectingWrongFolder(fileStillDenied: Bool) async throws {
        try await withBlockedRescan(deniedFileCount: 1) { model, jobs, jobID, _, folders in
            try await wait { !model.isWorking }
            let folder = try #require(model.blockedRescanFolder)
            #expect(folder == folders[0])
            let initialJobs = Set(try jobs.listJobs().map(\.id))
            model.allowRescanFolderAccess { _ in
                SecurityScopedResourceAccess(url: URL(fileURLWithPath: model.cardPath, isDirectory: true))
            }
            try #require(model.folderAccessFeedback?.text == L10n.tr("Choose \(folder.path) to restore access."))

            let file = try #require(try jobs.copyAttempts(jobID: jobID).first).claimedDestination
            try #require(chmod(folder.path, 0o700) == 0)
            if fileStillDenied {
                func changeFileAccess(_ arguments: [String]) throws {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/bin/chmod")
                    process.arguments = arguments + [file.path]
                    try process.run()
                    process.waitUntilExit()
                    try #require(process.terminationStatus == 0)
                }
                try changeFileAccess(["+a", "user:\(NSUserName()) deny readattr"])
                defer { try? changeFileAccess(["-N"]) }

                model.retryFailedImportOperation()
                try await wait { !model.isWorking }
                let error = SDImportError.recoveryFileUnavailable(file)
                #expect(model.importUIPhase == .failed)
                #expect(model.rescanAccessError == error)
                #expect(model.importFailure?.message.contains(error.localizedDescription) == true)
                #expect(model.blockedRescanFolder == nil)
                #expect(model.folderAccessFeedback == nil)
                #expect(Set(try jobs.listJobs().map(\.id)) == initialJobs)
            }

            model.retryFailedImportOperation()
            try await wait { !model.isWorking }
            let fresh = try #require(model.currentSummary)
            #expect(model.importUIPhase == .review)
            #expect(model.folderAccessFeedback == nil)
            #expect(model.rescanAccessError == nil)
            #expect(Set(try jobs.listJobs().map(\.id)) == initialJobs.union([fresh.jobID]))
            #expect(try jobs.copyAttempts(jobID: jobID).isEmpty)
        }
    }

    @Test("Back to Source dismisses the wrong-folder warning before scanning the same source again")
    func scanAfterReturningToSource() async throws {
        try await withBlockedRescan(deniedFileCount: 1) { model, jobs, jobID, _, _ in
            try await wait { !model.isWorking }
            let folder = try #require(model.blockedRescanFolder)
            let source = URL(fileURLWithPath: model.cardPath, isDirectory: true)
            let originalJobs = Set(try jobs.listJobs().map(\.id))
            model.allowRescanFolderAccess { _ in SecurityScopedResourceAccess(url: source) }
            try #require(model.folderAccessFeedback?.text == L10n.tr("Choose \(folder.path) to restore access."))

            model.recoverImportWorkspace()
            #expect(model.importUIPhase == .source)
            #expect(model.statusMessage == L10n.tr("Ready"))
            #expect(model.rescanAccessError == nil)
            #expect(model.folderAccessFeedback == nil)
            #expect(try jobs.copyAttempts(jobID: jobID).count == 1)

            try #require(chmod(folder.path, 0o700) == 0)
            model.scan()
            try await wait { !model.isWorking }
            let fresh = try #require(model.currentSummary)
            #expect(model.importUIPhase == .review)
            #expect(model.folderAccessFeedback == nil)
            #expect(fresh.scannedFiles == 2)
            #expect(fresh.jobID != jobID)
            #expect(Set(try jobs.listJobs().map(\.id)) == originalJobs.union([fresh.jobID]))
            #expect(try jobs.copyAttempts(jobID: jobID).isEmpty)
        }
    }

    @Test("Allow Access retries interrupted photos and movies without changing the default destination")
    func grantsRecoveryFolderAccess() async throws {
        try await withBlockedRescan(deniedFileCount: 2) { model, jobs, jobID, _, folders in
            try await wait { !model.isWorking }
            let defaults = model.importDefaults
            let first = folders[0]
            let second = folders[1]
            try #require(model.blockedRescanFolder == first)
            let initialJobs = Set(try jobs.listJobs().map(\.id))

            model.allowRescanFolderAccess { _ in nil }
            #expect(model.blockedRescanFolder == first)
            model.allowRescanFolderAccess { _ in SecurityScopedResourceAccess(url: second) }
            #expect(model.folderAccessFeedback?.text == L10n.tr("Choose \(first.path) to restore access."))
            #expect(Set(try jobs.listJobs().map(\.id)) == initialJobs)

            // Re-selecting a folder does not override its POSIX permissions.
            model.allowRescanFolderAccess { SecurityScopedResourceAccess(url: $0) }
            try await wait { !model.isWorking }
            #expect(model.blockedRescanFolder == first)
            let permissionMessage = L10n.tr("macOS still denies access to \(first.path). Change the folder’s permissions and try again.")
            #expect(model.statusMessage == permissionMessage)
            #expect(model.importFailure?.message == permissionMessage)
            #expect(Set(try jobs.listJobs().map(\.id)) == initialJobs)

            weak var firstGrant: SecurityScopedResourceAccess?
            model.allowRescanFolderAccess { folder in
                #expect(folder == first)
                let grant = SecurityScopedResourceAccess(
                    url: folder.deletingLastPathComponent(),
                    startAccess: { _ in chmod(folder.path, 0o700) == 0 },
                    stopAccess: { _ in }
                )
                firstGrant = grant
                return grant
            }
            try await wait { !model.isWorking }
            try #require(model.blockedRescanFolder == second)
            #expect(model.statusMessage.contains(SDImportError.recoveryFolderUnavailable(second).localizedDescription))
            #expect(firstGrant != nil)
            #expect(try jobs.copyAttempts(jobID: jobID).count == 1)

            model.allowRescanFolderAccess { folder in
                SecurityScopedResourceAccess(
                    url: folder, startAccess: { _ in chmod(folder.path, 0o700) == 0 }, stopAccess: { _ in }
                )
            }
            try await wait { !model.isWorking }
            #expect(model.blockedRescanFolder == nil)
            let fresh = try #require(model.currentSummary)
            #expect(fresh.jobID != jobID)
            #expect(Set(try jobs.listJobs().map(\.id)) == initialJobs.union([fresh.jobID]))
            #expect(fresh.scannedFiles == 2)
            #expect(try jobs.copyAttempts(jobID: jobID).isEmpty)
            #expect(model.importDefaults == defaults)
            #expect(firstGrant != nil)
            model.importAnotherCard()
            try await wait { firstGrant == nil }
        }
    }

    private func withBlockedRescan(
        deniedFileCount: Int,
        perform: (AppModel, JobRepository, String, String, [URL]) async throws -> Void
    ) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let state = root.appendingPathComponent("State", isDirectory: true)
        let source = root.appendingPathComponent("Card", isDirectory: true)
        let destination = root.appendingPathComponent("Destination", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        for name in ["A.jpg", "B.mov"] {
            try Data(name.utf8).write(to: source.appendingPathComponent(name))
        }

        let suite = "HistoryRescanTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(
            purchaseManager: PurchaseManager(distribution: .direct, startsStoreTask: false),
            defaults: defaults, startsBootstrap: false
        )
        model.bootstrap(at: state, startsRuntimeServices: false)
        let pool = try DatabasePoolFactory(databaseURL: state.appendingPathComponent("state.sqlite")).makeMigratedPool()
        let jobs = JobRepository(pool: pool)
        let scanner = MediaScanner(jobRepository: jobs, dedupeRepository: DedupeRepository(pool: pool))
        let jobID = "blocked-rescan"
        let otherID = "previous-import"
        for id in [otherID, jobID] {
            try scanner.scan(ScanRequest(
                mountURL: source, volumeName: "Card", location: "History",
                roots: DestinationRoots(photosURL: destination, videosURL: destination),
                reportsDirectoryURL: state.appendingPathComponent("Reports"), jobID: id
            ))
            try jobs.updateJobStatus(id: id, status: id == jobID ? .importing : .failed)
        }

        var folders: [URL] = []
        defer { for folder in folders { _ = chmod(folder.path, 0o700) } }
        let rows = try jobs.fetchJobFiles(jobID: jobID)
        for file in rows.prefix(deniedFileCount) {
            var attempt = ImportCopyAttempt(
                id: UUID(), fileID: try #require(file.id), jobID: jobID, sourcePath: file.sourcePath,
                destinationPath: try #require(file.plannedDestinationPath),
                fingerprint: .compute(size: file.size, modificationDateString: file.modificationDateString)
            )
            let recoveryFolder = attempt.claimedDestination.deletingLastPathComponent()
            try fm.createDirectory(at: recoveryFolder, withIntermediateDirectories: true)
            attempt.destinationDirectory = ImportCopyDirectoryIdentity(at: attempt.destination.deletingLastPathComponent())
            try #require(attempt.destinationDirectory != nil)
            attempt.rollbackRequested = true
            try jobs.beginCopyAttempt(attempt)
            try Data("retained".utf8).write(to: attempt.claimedDestination)
            try #require(chmod(recoveryFolder.path, 0) == 0)
            folders.append(recoveryFolder)
        }
        model.jobs = try jobs.listImportHistoryJobs()
        model.openImportInHistory(jobID: jobID)
        try await wait { !model.isHistoryDetailLoading }
        try #require(Set(model.selectedJobFiles.map(\.filename)) == ["A.jpg", "B.mov"])
        try #require(model.selectedJobFiles.allSatisfy { $0.error == nil })
        model.rescanSource(startingAt: source.path, recoveringJobID: jobID) { _ in source }
        try #require(model.isWorking)
        try await perform(model, jobs, jobID, otherID, folders)
    }

    private func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }
}
