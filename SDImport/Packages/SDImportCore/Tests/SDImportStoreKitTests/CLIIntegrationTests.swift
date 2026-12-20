#if DEBUG
import Darwin
import SDImportCore
import StoreKit
import StoreKitTest
import SwiftUI
import XCTest
@testable import SDImportForMac

/// Exercise the host's own StoreKit manager under the scheme's local store.
@MainActor
final class CLIIntegrationTests: XCTestCase {
    private let cli = ImportCLI.shared

    private func localStore() async throws -> SKTestSession {
        let session = try SKTestSession(configurationFileNamed: "SDImport")
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        guard case .verified(let app) = try await AppTransaction.shared, app.environment == .xcode else {
            throw NSError(domain: "Local Xcode StoreKit session required", code: 1)
        }
        return session
    }

    private func reply(_ arguments: String...) async throws -> [String: Any] {
        let data = try await CLITransport.send(arguments)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // Use the real signed listener, but keep the client's write side open until
    // the host replies. Waiting for EOF here used to drop a complete request.
    private func sendChunks(_ chunks: [Data], sendEOF: Bool = false) async throws -> Data {
        try await Task.detached {
            try CLITransport.withConnection { fd in
                let connection = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                for chunk in chunks { try connection.write(contentsOf: chunk) }
                if sendEOF { shutdown(fd, SHUT_WR) }
                return try connection.readToEnd() ?? Data()
            }
        }.value
    }

    func testStatusAndPrepareCompleteWithoutClientEOF() async throws {
        let (_, card, _) = try selectFolders()
        try Data("fixture".utf8).write(to: card.appendingPathComponent("frame.jpg"))
        let status = try await sendChunks([CLITransport.encodeRequest(["status"])])
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: status) as? [String: Any])
        XCTAssertEqual(state["busy"] as? Bool, false)

        let request = try CLITransport.encodeRequest(["prepare"])
        let response = try await sendChunks([request.prefix(5), request.dropFirst(5).dropLast(), request.suffix(1)])
        let accepted = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
        let job = try XCTUnwrap(accepted["jobID"] as? String)
        let ready = try await idle()
        XCTAssertEqual(ready["jobID"] as? String, job)
        XCTAssertEqual(ready["phase"] as? String, "review")
    }

    func testRequestFramingWorksWithOlderClientsAndHosts() async throws {
        let previous = cli.mode
        defer { cli.setMode(previous) }
        cli.setMode(.readOnly)

        // The old host decodes the entire stream, including the terminator.
        let legacy = try JSONEncoder().encode(["status"])
        let framed = try CLITransport.encodeRequest(["status"])
        XCTAssertEqual(framed, legacy + Data([10]))
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: framed), ["status"])

        // An old client only sends EOF and expects one compact reply.
        let response = try await sendChunks([legacy], sendEOF: true)
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
        XCTAssertNotNil(state["phase"])
        XCTAssertFalse(response.contains(10))
    }

    func testFramedRequestLimitsAndMalformedInput() async throws {
        let previous = cli.mode
        defer { cli.setMode(previous) }
        cli.setMode(.readOnly)
        let status = try JSONEncoder().encode(["status"])
        let atLimit = status + Data(repeating: 0x20, count: 1024 - status.count)
        let response = try await sendChunks([atLimit + Data([10])])
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
        XCTAssertNotNil(state["phase"])
        XCTAssertThrowsError(try CLITransport.encodeRequest([String(repeating: "x", count: 1024)]))

        for invalid in [Data([10]), status.dropLast() + Data([10]), atLimit + Data([0x20, 10]),
                        status + Data([10]) + status + Data([10])] {
            let reply = try await sendChunks([invalid])
            XCTAssertTrue(reply.isEmpty)
        }
    }

    func testUngrantedSourceIsRejectedEvenWhenReadable() async throws {
        let model = try XCTUnwrap(cli.model)
        let previous = cli.mode
        let onboarding = model.hasCompletedOnboarding
        model.hasCompletedOnboarding = true
        let original = model.cardPath
        defer {
            model.hasCompletedOnboarding = onboarding
            model.cardPath = original
            model.validatePaths()
            cli.setMode(previous)
        }
        cli.setMode(.readOnly)
        model.cardPath = FileManager.default.temporaryDirectory.path
        let permissions = try await reply("permissions")
        XCTAssertEqual(permissions["source"] as? Bool, false)
        let scan = try await reply("scan")
        XCTAssertEqual(scan["error"] as? String, "permission_required")
    }

    func testModesAndStoreKit() async throws {
        let session = try await localStore()
        let previous = cli.mode
        defer {
            cli.setMode(previous)
            session.clearTransactions()
        }

        cli.setMode(.off)
        let disabled = try await reply("access")
        XCTAssertEqual(disabled["error"] as? String, "disabled")
        cli.setMode(.readOnly)
        for command in [["prepare"], ["import", UUID().uuidString], ["cancel", UUID().uuidString],
                        ["retry", "123"], ["eject", "123"]] {
            let data = try await CLITransport.send(command)
            let error = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(error["error"] as? String, "read_only")
        }
        let unknown = try await reply("history", "--db", "/tmp/other")
        XCTAssertEqual(unknown["error"] as? String, "invalid_request")
        let manager = try XCTUnwrap(cli.purchases)
        manager.startObservingTransactions()
        func expect(trial: Bool = false, lifetime: Bool = false) async throws {
            for _ in 0..<10 {
                await manager.refreshStoreState()
                if !manager.isPerformingStoreOperation && manager.hasActiveTrial == trial
                    && manager.hasLifetimeUnlock == lifetime { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let result = try await reply("access")
            XCTAssertEqual(result["hostPID"] as? Int32, getpid())
            XCTAssertEqual(result["hasActiveTrial"] as? Bool, trial)
            XCTAssertEqual(result["hasLifetimeUnlock"] as? Bool, lifetime)
            XCTAssertEqual(result["canStartImport"] as? Bool, trial || lifetime)
            XCTAssertEqual(result["canStartImport"] as? Bool, manager.canStartImport)
        }

        try await expect()
        await manager.startTrial()
        try await expect(trial: true)
        try session.refundTransaction(identifier: XCTUnwrap(session.allTransactions().last).identifier)
        try await expect()
        await manager.purchase()
        try await expect(lifetime: true)
        try session.refundTransaction(identifier: XCTUnwrap(session.allTransactions().last).identifier)
        try await expect()
    }

    private func idle() async throws -> [String: Any] {
        for _ in 0..<200 {
            let status = try await reply("status")
            if status["busy"] as? Bool == false { return status }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw NSError(domain: "CLI operation timed out", code: 1)
    }

    private func selectFolders() throws -> (AppModel, URL, URL) {
        let model = try XCTUnwrap(cli.model)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let card = root.appendingPathComponent("Card")
        let library = root.appendingPathComponent("Library")
        for folder in [card, library] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        addTeardownBlock { @MainActor in
            ImportCLI.shared.setMode(.off)
            model.importAnotherCard()
            try? FileManager.default.removeItem(at: root)
        }

        model.hasCompletedOnboarding = true
        model.portableImportReceiptsEnabled = false
        model.selectSourcePath(card.path)
        model.selectPhotosPath(library.path)
        model.selectVideosPath(library.path)
        XCTAssertTrue(model.retainSelectedFolderAccess(.source, url: card, persistBookmark: true))
        XCTAssertTrue(model.retainSelectedFolderAccess(.photos, url: library, persistBookmark: true))
        XCTAssertTrue(model.retainSelectedFolderAccess(.videos, url: library, persistBookmark: true))
        model.location = "Review"
        model.saveImportDraftAsDefaults()
        cli.setMode(.full)
        return (model, card, library)
    }

    private func prepare() async throws -> String {
        let response = try await reply("prepare")
        let id = try XCTUnwrap(response["jobID"] as? String, "\(response)")
        let ready = try await idle()
        XCTAssertEqual(ready["phase"] as? String, "review")
        XCTAssertEqual(ready["jobID"] as? String, id)
        return id
    }

    func testReviewImportHistoryAndVerification() async throws {
        let manager = try XCTUnwrap(cli.purchases)
        let session = try await localStore()
        defer { session.clearTransactions() }
        let (model, card, library) = try selectFolders()
        let original = card.appendingPathComponent("sample.jpg")
        try Data("fixture".utf8).write(to: original)
        let initialJobs = model.jobs
        cli.setMode(.readOnly)
        let permissions = try await reply("permissions")
        XCTAssertEqual(permissions["source"] as? Bool, true)
        XCTAssertEqual(permissions["photos"] as? Bool, true)
        let scan = try await reply("scan")
        let inventory = try await idle()["inspection"] as? [String: Any]
        XCTAssertEqual(inventory?["operationID"] as? String, scan["operationID"] as? String)
        XCTAssertEqual((inventory?["counts"] as? [String: Int])?["photo"], 1)
        XCTAssertNil(model.currentSummary)
        XCTAssertEqual(model.jobs, initialJobs)
        cli.setMode(.full)
        model.portableImportReceiptsEnabled = true
        let blocked = try await reply("prepare")
        XCTAssertEqual(blocked["error"] as? String, "use_app")
        model.portableImportReceiptsEnabled = false
        let job = try await prepare()
        let first = try await reply("review")
        let stale = try XCTUnwrap(first["planID"] as? String, "\(first)")
        cli.setMode(.readOnly)
        let readOnly = try await reply("review")
        XCTAssertNil(readOnly["planID"])
        cli.setMode(.full)
        let invalid = try await reply("import", stale)
        XCTAssertEqual(invalid["error"] as? String, "plan_stale")
        let preview = try await reply("review")
        let plan = try XCTUnwrap(preview["planID"] as? String)
        XCTAssertEqual(preview["copyBytes"] as? Int, 7)
        manager.startObservingTransactions()
        await manager.refreshStoreState()
        for _ in 0..<100 where manager.isPerformingStoreOperation {
            try await Task.sleep(for: .milliseconds(50))
        }
        let locked = try await reply("import", plan)
        XCTAssertEqual(locked["error"] as? String, "purchase_required")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: library.path).isEmpty)
        await manager.purchase()
        XCTAssertTrue(manager.hasLifetimeUnlock)
        model.location = "new shoot"
        let changed = try await reply("import", plan)
        XCTAssertEqual(changed["error"] as? String, "plan_stale")
        let final = try await reply("review")
        let token = try XCTUnwrap(final["planID"] as? String)
        let accepted = try await reply("import", token)
        XCTAssertEqual(accepted["jobID"] as? String, job, "\(accepted)")
        let complete = try await idle()
        XCTAssertEqual(complete["phase"] as? String, "completed")
        let history = try await reply("history")
        let entry = try XCTUnwrap((history["jobs"] as? [[String: Any]])?.first { $0["jobID"] as? String == job })
        XCTAssertEqual(entry["fromCLI"] as? Bool, true)
        XCTAssertEqual(model.jobs.first { $0.id == job }?.importedFiles, 1)
        let copy = try XCTUnwrap(model.selectedJobFiles.first?.finalDestinationPath)
        XCTAssertTrue(copy.hasPrefix(library.path + "/"))
        let replay = try await reply("import", token)
        XCTAssertEqual(replay["error"] as? String, "plan_stale")
        cli.setMode(.readOnly)
        for key in ["verified", "mismatched"] {
            let verification = try await reply("verify", job)
            XCTAssertEqual(verification["accepted"] as? Bool, true)
            let result = try await idle()["inspection"] as? [String: Any]
            XCTAssertEqual((result?["counts"] as? [String: Int])?[key], 1)
            try Data("changed".utf8).write(to: URL(fileURLWithPath: copy))
        }
        XCTAssertEqual(try Data(contentsOf: original), Data("fixture".utf8))
        cli.setMode(.full)
        let alreadyDone = try await reply("cancel", try XCTUnwrap(accepted["operationID"] as? String))
        XCTAssertEqual(alreadyDone["error"] as? String, "operation_stale")
        let eject = try await reply("eject", job)
        XCTAssertEqual(eject["error"] as? String, "cannot_eject")
        let retry = try await reply("retry", job)
        XCTAssertEqual(retry["error"] as? String, "use_app")
    }

    private func unlockedStore() async throws -> SKTestSession {
        let session = try await localStore()
        let manager = try XCTUnwrap(cli.purchases)
        manager.startObservingTransactions()
        await manager.refreshStoreState()
        for _ in 0..<100 where manager.isPerformingStoreOperation {
            try await Task.sleep(for: .milliseconds(50))
        }
        if !manager.hasLifetimeUnlock { await manager.purchase() }
        XCTAssertTrue(manager.canStartImport)
        return session
    }

    func testPrepareUsesLatestSavedPhotoFolderEvenWhenVideosStillUseOldFolder() async throws {
        let session = try await unlockedStore()
        defer { session.clearTransactions() }
        let (model, card, shared) = try selectFolders()
        let photos = shared.deletingLastPathComponent().appendingPathComponent("Photos")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
        let bytes = Data("updated settings".utf8)
        try bytes.write(to: card.appendingPathComponent("updated.jpg"))
        // Match the Settings picker while the source page is open.
        XCTAssertTrue(model.retainSelectedFolderAccess(.photos, url: photos, persistBookmark: true))
        model.importDefaults.photosPath = photos.path
        model.defaultDestinationPathDidChange()
        XCTAssertTrue(model.savePreferences(selectedDestination: .photos))

        let job = try await prepare()
        let review = try await reply("review")
        let started = try await reply("import", XCTUnwrap(review["planID"] as? String))
        XCTAssertEqual(started["jobID"] as? String, job)
        let finished = try await idle()
        XCTAssertEqual(finished["phase"] as? String, "completed")
        let path = try XCTUnwrap(model.selectedJobFiles.first?.finalDestinationPath)
        XCTAssertTrue(path.hasPrefix(photos.path + "/"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: shared.path).isEmpty)
    }

    func testPrepareDoesNotSavePendingOrRejectedDestinationEdits() async throws {
        let (model, card, library) = try selectFolders()
        let draft = library.appendingPathComponent("Draft")
        let videos = library.deletingLastPathComponent().appendingPathComponent("NotGranted")
        for folder in [draft, videos] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        try Data("photo".utf8).write(to: card.appendingPathComponent("original.jpg"))
        let db = try XCTUnwrap(ImportCLI.testDirectory).appendingPathComponent("state.sqlite")
        let settings = try SettingsRepository(pool: DatabasePoolFactory(databaseURL: db).makeMigratedPool())
        model.importDefaults.photosPath = draft.path
        let pending = try await reply("prepare")
        XCTAssertEqual(pending["error"] as? String, "use_app")
        XCTAssertNil(pending["accepted"])

        model.importDefaults.videosPath = videos.path
        await model.validateAndSaveDestinationSettings()
        XCTAssertEqual(model.settingsFeedback?.role, .error)
        // Saving another preference must not promote rejected text-field edits.
        model.themePreferenceDidChange()
        let access = try await reply("permissions")
        XCTAssertEqual(access["photos"] as? Bool, false)
        XCTAssertEqual(access["videos"] as? Bool, false)
        let rejected = try await reply("prepare")
        XCTAssertEqual(rejected["error"] as? String, "use_app")
        XCTAssertEqual(try settings.fetchConfiguration()?.photosPath, library.path)
        XCTAssertEqual(try settings.fetchConfiguration()?.videosPath, library.path)
        XCTAssertEqual(model.photosPath, library.path)
        XCTAssertNil(model.currentSummary)

        model.importDefaults.videosPath = library.path
        await model.validateAndSaveDestinationSettings()
        _ = try await prepare()
        let planned = try XCTUnwrap(model.previewRows.first?.destinationPath)
        XCTAssertTrue(planned.hasPrefix(draft.path + "/"))
    }

    func testPermissionsFollowSavedFoldersWithoutEditingTheReview() async throws {
        let (model, card, oldPhotos) = try selectFolders()
        let root = oldPhotos.deletingLastPathComponent()
        let videos = root.appendingPathComponent("Videos")
        let photos = root.appendingPathComponent("NewPhotos")
        for folder in [videos, photos] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        model.selectVideosPath(videos.path)
        XCTAssertTrue(model.retainSelectedFolderAccess(.videos, url: videos, persistBookmark: true))
        model.saveImportDraftAsDefaults()
        try Data("photo".utf8).write(to: card.appendingPathComponent("original.jpg"))
        XCTAssertTrue(model.retainSelectedFolderAccess(.photos, url: photos, persistBookmark: true))
        model.importDefaults.photosPath = photos.path
        await model.validateAndSaveDestinationSettings()
        let permissions = try await reply("permissions")
        XCTAssertEqual(permissions["photos"] as? Bool, true)
        XCTAssertEqual(permissions["videos"] as? Bool, true)
        XCTAssertEqual(model.photosPath, oldPhotos.path)

        _ = try await prepare()
        XCTAssertEqual(model.photosPath, photos.path)
        model.selectPhotosPath(oldPhotos.path)
        let edited = model.currentImportDraft
        let duringReview = try await reply("permissions")
        XCTAssertEqual(duringReview["photos"] as? Bool, false)
        XCTAssertEqual(model.currentImportDraft, edited)
    }

    func testNextPrepareRestoresDefaultsAfterAOneTimeDestination() async throws {
        let session = try await unlockedStore()
        defer { session.clearTransactions() }
        let (model, card, library) = try selectFolders()
        try Data("first".utf8).write(to: card.appendingPathComponent("first.jpg"))
        _ = try await prepare()
        let temporary = library.deletingLastPathComponent().appendingPathComponent("OneTime")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        let bookmark = try temporary.bookmarkData(options: .withSecurityScope)
        var stale = false
        let selected = try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, bookmarkDataIsStale: &stale)
        XCTAssertTrue(model.retainSelectedFolderAccess(.photos, url: selected, persistBookmark: false))
        model.selectPhotosPath(temporary.path)
        model.location = "Only once"
        model.importCurrentJob()
        let first = try await idle()
        XCTAssertEqual(first["phase"] as? String, "completed")
        let path = try XCTUnwrap(model.selectedJobFiles.first?.finalDestinationPath)
        XCTAssertTrue(path.hasPrefix(temporary.path + "/"))

        try Data("second".utf8).write(to: card.appendingPathComponent("second.jpg"))
        let job = try await prepare()
        XCTAssertEqual(model.photosPath, library.path)
        XCTAssertEqual(model.location, "Review")
        let review = try await reply("review")
        let token = try XCTUnwrap(review["planID"] as? String)
        let started = try await reply("import", token)
        XCTAssertEqual(started["jobID"] as? String, job)
        let complete = try await idle()
        XCTAssertEqual(complete["phase"] as? String, "completed")
        let second = try XCTUnwrap(model.selectedJobFiles.first { $0.filename == "second.jpg" }?.finalDestinationPath)
        XCTAssertTrue(second.hasPrefix(library.path + "/"))
        XCTAssertFalse(second.contains("Only once"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: second)), Data("second".utf8))
    }

    func testCancellingAcceptedImportBeforeCopyAllowsFreshPreparation() async throws {
        let session = try await unlockedStore()
        defer { session.clearTransactions() }
        let (model, card, library) = try selectFolders()
        try Data("cancel".utf8).write(to: card.appendingPathComponent("cancel.jpg"))
        let job = try await prepare()
        let review = try await reply("review")
        let token = try XCTUnwrap(review["planID"] as? String)
        // Keep the main actor until cancellation so the worker cannot start copying.
        let start = try XCTUnwrap(JSONSerialization.jsonObject(with: cli.handle(["import", token])) as? [String: Any])
        let operation = try XCTUnwrap(start["operationID"] as? String)
        let cancelled = try XCTUnwrap(JSONSerialization.jsonObject(with: cli.handle(["cancel", operation])) as? [String: Any])
        XCTAssertEqual(cancelled["accepted"] as? Bool, true)
        let status = try await idle()
        XCTAssertEqual(status["phase"] as? String, "cancelled")
        XCTAssertEqual(status["copied"] as? Int, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: library.path).isEmpty)
        let saved = try await reply("status", job)
        XCTAssertEqual(saved["status"] as? String, "cancelled")
        XCTAssertEqual(saved["fromCLI"] as? Bool, true)
        XCTAssertEqual(saved["canRetry"] as? Bool, true)
        XCTAssertFalse(model.canRestartCancelledPreparation(jobID: "unrelated"))
        let originalName = model.location
        model.location = "Edited"
        let blocked = try await reply("prepare")
        XCTAssertEqual(blocked["error"] as? String, "use_app")
        model.location = originalName
        let next = try await prepare()
        XCTAssertNotEqual(next, job)
        XCTAssertEqual(model.previewTotals.copyFiles, 1)
        let stale = try await reply("import", token)
        XCTAssertEqual(stale["error"] as? String, "plan_stale")
    }

    func testListenerContentionDoesNotPersistFullAccess() {
        defer { cli.setMode(.off) }
        cli.setMode(.readOnly)
        XCTAssertFalse(cli.settingsError)
        let competing = ImportCLI()
        competing.setMode(.full)
        XCTAssertTrue(competing.settingsError)
        XCTAssertEqual(competing.mode, .off)
        XCTAssertEqual(ImportCLI.savedMode, .readOnly)
    }

    func testHistoryCommandsWaitForRefresh() throws {
        let model = try XCTUnwrap(cli.model)
        defer { cli.setMode(.off) }
        cli.setMode(.full)
        model.refreshHistory()
        XCTAssertTrue(model.isHistoryLoading)
        // Stay on the main actor so the refresh cannot complete between commands.
        for command in [["history"], ["status", "123"], ["verify", "123"], ["retry", "123"]] {
            let response = try XCTUnwrap(JSONSerialization.jsonObject(with: cli.handle(command)) as? [String: Any])
            XCTAssertEqual(response["error"] as? String, "loading", "\(command)")
        }
    }

    func testSamePathWithDifferentVolumeIsRejectedForVerifyAndRetry() async throws {
        let (model, card, library) = try selectFolders()
        let original = model.jobs
        defer { model.jobs = original }
        let current = try XCTUnwrap(card.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        let recorded = UUID().uuidString
        XCTAssertNotEqual(recorded, current)
        model.jobs = [.init(
            id: "swapped-card", createdAt: Date(), mountPath: card.path, volumeUUID: recorded,
            location: "", photosRoot: library.path, videosRoot: library.path, status: .cancelled, importedFiles: 1
        )]
        for command in ["verify", "retry"] {
            let response = try await reply(command, "swapped-card")
            XCTAssertEqual(response["error"] as? String, "source_changed")
        }
        XCTAssertNil(model.importAttempt)
    }

    func testVerificationFollowsPartialRecordingIntoOneTimeRetryFolder() async throws {
        let session = try await unlockedStore()
        defer { session.clearTransactions() }
        let (model, card, library) = try selectFolders()
        for lens in ["00", "10"] {
            let name = "VID_20181001_210458_\(lens)_007.insv"
            try Data(name.utf8).write(to: card.appendingPathComponent(name))
        }
        let id = try await prepare()
        let temporary = library.deletingLastPathComponent().appendingPathComponent("OneTime")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        let bookmark = try temporary.bookmarkData(options: .withSecurityScope)
        var stale = false
        let selected = try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, bookmarkDataIsStale: &stale)
        XCTAssertTrue(model.retainSelectedFolderAccess(.videos, url: selected, persistBookmark: false))
        model.selectVideosPath(temporary.path)
        // Seed a partial import in the host's isolated test database.
        let db = try XCTUnwrap(ImportCLI.testDirectory).appendingPathComponent("state.sqlite")
        let repository = try JobRepository(pool: DatabasePoolFactory(databaseURL: db).makeMigratedPool())
        let files = try repository.fetchJobFiles(jobID: id)
        XCTAssertEqual(files.count, 2)
        let first = try XCTUnwrap(files.first)
        let copy = temporary.appendingPathComponent(first.filename)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: first.sourcePath), to: copy)
        try repository.updateFileCopyStatus(id: XCTUnwrap(first.id), status: .copied, finalDestinationPath: copy.path)
        try repository.updateFileCopyStatus(id: XCTUnwrap(files.last?.id), status: .failed)
        try repository.refreshImportTotals(jobID: id, finalStatus: .importedWithErrors)
        let job = try XCTUnwrap(repository.fetchJob(id: id))
        XCTAssertEqual(job.importedFiles, 0)
        XCTAssertEqual(job.failedFiles, 1)
        model.selectSourcePath(card.path)
        model.jobs.insert(job, at: 0)

        let verification = try await reply("verify", id)
        XCTAssertEqual(verification["accepted"] as? Bool, true)
        let result = try await idle()["inspection"] as? [String: Any]
        XCTAssertEqual((result?["counts"] as? [String: Int])?["verified"], 1)

        let retry = try await reply("retry", id)
        let next = try XCTUnwrap(retry["jobID"] as? String)
        _ = try await idle()
        XCTAssertEqual(model.videosPath, library.path)
        let review = try await reply("review")
        let started = try await reply("import", XCTUnwrap(review["planID"] as? String))
        XCTAssertEqual(started["jobID"] as? String, next)
        let finished = try await idle()
        XCTAssertEqual(finished["phase"] as? String, "completed")
        let lens = try XCTUnwrap(model.selectedJobFiles.first { $0.copyStatus == .copied })
        let path = try XCTUnwrap(lens.finalDestinationPath)
        XCTAssertTrue(path.hasPrefix(temporary.path + "/"))
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: lens.sourcePath, andPath: path))
        let verifyRetry = try await reply("verify", next)
        XCTAssertEqual(verifyRetry["accepted"] as? Bool, true)
        let inspection = try await idle()["inspection"] as? [String: Any]
        XCTAssertEqual((inspection?["counts"] as? [String: Int])?["verified"], 1)
        XCTAssertFalse(model.cliFolderAccesses(verifying: "unrelated").contains { $0.url.path == temporary.path })
    }

    func testDuplicateVideoReviewCanRefreshUnlessEdited() async throws {
        let (model, card, _) = try selectFolders()
        let movie = card.appendingPathComponent("existing.mp4")
        try Data("existing".utf8).write(to: movie)
        _ = try await prepare()
        let copy = URL(fileURLWithPath: try XCTUnwrap(model.previewRows.first?.destinationPath))
        model.importAnotherCard()
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: movie, to: copy)

        _ = try await prepare()
        let duplicate = try await reply("review")
        XCTAssertEqual(model.currentSummary?.newFiles, 1)
        XCTAssertEqual(duplicate["copyFiles"] as? Int, 0)
        XCTAssertEqual(duplicate["blocking"] as? Int, 0)
        let name = model.location
        model.location = "Edited"
        let blocked = try await reply("prepare")
        XCTAssertEqual(blocked["error"] as? String, "use_app")
        model.location = name
        try Data("new".utf8).write(to: card.appendingPathComponent("new.mp4"))
        _ = try await prepare()
        let refreshed = try await reply("review")
        XCTAssertEqual(refreshed["copyFiles"] as? Int, 1)
    }

    func testTerminalAndPipedOutputContainTheSameHelp() async throws {
        let terminal = await CLITransport.output(for: ["help"], isTerminal: true)
        let pipe = await CLITransport.output(for: ["help"], isTerminal: false)
        XCTAssertEqual(terminal.exitCode, 0)
        XCTAssertEqual(pipe.exitCode, 0)
        XCTAssertEqual(terminal.data.last, 10)
        XCTAssertGreaterThan(terminal.data.filter { $0 == 10 }.count, 1)
        XCTAssertEqual(pipe.data.last, 10)
        XCTAssertEqual(pipe.data.filter { $0 == 10 }.count, 1)
        let help = try XCTUnwrap(JSONSerialization.jsonObject(with: terminal.data) as? NSDictionary)
        XCTAssertEqual(help, try JSONSerialization.jsonObject(with: pipe.data) as? NSDictionary)
        XCTAssertEqual(help["version"] as? Int, 1)
        XCTAssertEqual(help["settings"] as? String, "Settings > Advanced > Command-Line Access")

        let pretty = await CLITransport.output(for: ["--help", "--pretty"], isTerminal: false)
        let compact = await CLITransport.output(for: ["--compact", "help"], isTerminal: true)
        XCTAssertEqual(pretty.data, terminal.data)
        XCTAssertEqual(compact.data, pipe.data)
    }

    func testOutputFlagsStayLocalAndPreserveAccessErrors() async throws {
        let previous = cli.mode
        defer { cli.setMode(previous) }
        cli.setMode(.off)
        let disabled = await CLITransport.output(for: ["status", "--compact"], isTerminal: true)
        XCTAssertEqual(disabled.exitCode, 1)
        XCTAssertEqual(disabled.data, CLITransport.json(["error": "disabled"]) + Data([10]))

        cli.setMode(.readOnly)
        let status = await CLITransport.output(for: ["status", "--pretty"], isTerminal: false)
        XCTAssertEqual(status.exitCode, 0)
        XCTAssertGreaterThan(status.data.filter { $0 == 10 }.count, 1)
        let denied = await CLITransport.output(for: ["--pretty", "prepare"], isTerminal: false)
        XCTAssertEqual(denied.exitCode, 1)
        let error = try XCTUnwrap(JSONSerialization.jsonObject(with: denied.data) as? [String: Any])
        XCTAssertEqual(error["error"] as? String, "read_only")
    }

    func testInvalidFormattingCannotBeMistakenForAJobID() async {
        for args in [["status", "--pretty", "--compact"], ["--pretty", "status", "--pretty"],
                     ["verify", "--compact"], ["retry", "--pretty", "job"], ["--compact", "import"]] {
            let invalid = await CLITransport.output(for: args, isTerminal: false)
            XCTAssertEqual(invalid.exitCode, 2, "\(args)")
        }
    }

    func testCommandLineAccessAppearsOnlyInAdvancedSettings() async throws {
        let suite = "SettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = try XCTUnwrap(cli.purchases)
        let frame = NSRect(x: 0, y: 0, width: 820, height: 720)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func labels(_ view: NSView) -> [String] {
            if let picker = view as? NSSegmentedControl {
                return (0..<picker.segmentCount).compactMap { picker.label(forSegment: $0) }
            }
            return view.subviews.flatMap { labels($0) }
        }
        for pane in ["advanced", "general"] {
            let model = AppModel(purchaseManager: manager, defaults: defaults, startsBootstrap: false)
            defaults.set(pane, forKey: "SDImport.selectedSettingsPane")
            let view = NSHostingView(rootView: SettingsView(appUpdater: AppUpdater())
                .defaultAppStorage(defaults)
                .environmentObject(model)
                .environmentObject(manager))
            window.contentView = view
            let expected = pane == "advanced" ? L10n.tr("Full Access") : L10n.tr("System")
            for _ in 0..<50 {
                if labels(view).contains(expected) { break }
                try await Task.sleep(for: .milliseconds(40))
            }
            let values = labels(view)
            XCTAssertTrue(values.contains(expected), pane)
            XCTAssertEqual(values.contains(L10n.tr("Full Access")), pane == "advanced")
        }
    }

    func testSettingsCopyAShellQuotedHelpCommandAndLinkToLocalizedGuide() {
        let url = URL(fileURLWithPath: "/Applications/Pat's $Apps/SD Card Import")
        XCTAssertEqual(CLITransport.helpCommand(executableURL: url), #"'/Applications/Pat'\''s $Apps/SD Card Import' --cli help"#)
        for language in AppLanguage.allCases where language != .system {
            let guide = AppSupport.commandLineGuideURL(language: language)
            XCTAssertEqual(guide.host, "sd.jenny.media")
            XCTAssertEqual(guide.fragment, "command-line")
            XCTAssertEqual(guide.path, language == .english ? "/user-guide.html" : "/\(language.rawValue)/user-guide.html")
            XCTAssertEqual(guide.query, language == .english ? "lang=en" : nil)
        }
    }

    func testOnlyExplicitCommandsAndIdentifiersAreAccepted() {
        for args in [[], ["--db"], ["scan", "/"], ["import"], ["import", "--force"], ["retry", "../db"],
                     ["verify", ""], ["cancel", "current"], ["status", "a", "b"], ["eject", "/Volumes/Card"]] {
            XCTAssertNil(CLICommand.parse(args))
        }
        XCTAssertEqual(CLICommand.parse(["status", "20261201-122233-abc123"]), .status)
        XCTAssertEqual(CLICommand.parse(["import", UUID().uuidString]), .import)
        XCTAssertEqual(CLICommand.allCases.filter(\.requiresFullAccess), [.prepare, .import, .retry, .cancel, .eject])
    }
}
#endif
