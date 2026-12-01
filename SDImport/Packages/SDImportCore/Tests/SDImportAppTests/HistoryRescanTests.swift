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
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let state = root.appendingPathComponent("State", isDirectory: true)
        let source = root.appendingPathComponent("Card", isDirectory: true)
        let destination = root.appendingPathComponent("Destination", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        for name in ["A.mov", "B.mov"] {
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

        let file = try #require(jobs.fetchJobFiles(jobID: jobID).first)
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
        defer { _ = chmod(recoveryFolder.path, 0o700) }

        model.jobs = try jobs.listImportHistoryJobs()
        model.openImportInHistory(jobID: jobID)
        try await wait { !model.isHistoryDetailLoading }
        try #require(model.selectedJobFiles.map(\.filename) == ["A.mov", "B.mov"])
        try #require(model.selectedJobFiles.allSatisfy { $0.error == nil })
        model.rescanSource(startingAt: source.path, recoveringJobID: jobID) { _ in source }
        try #require(model.isWorking)
        if changeSelection {
            model.refreshHistory()
            model.openImportInHistory(jobID: otherID)
        }
        try await wait { !model.isWorking && !model.isHistoryLoading && !model.isHistoryDetailLoading }
        model.selectPanel(.history)

        let warning = SDImportError.recoveryFolderUnavailable(recoveryFolder)
        #expect(model.statusMessage.contains(recoveryFolder.path))
        let stored = try jobs.fetchJobFiles(jobID: jobID)
        #expect(stored.count == 2)
        #expect(stored.first { $0.id == file.id }?.error == warning.localizedDescription)
        let selectedID = changeSelection ? otherID : jobID
        #expect(model.selectedJobID == selectedID)
        #expect(model.selectedJobFiles == (try jobs.fetchJobFiles(jobID: selectedID)))
    }

    private func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }
}
