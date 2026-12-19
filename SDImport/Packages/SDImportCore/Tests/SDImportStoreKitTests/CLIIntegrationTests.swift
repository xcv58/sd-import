#if DEBUG
import StoreKit
import StoreKitTest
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

    func testReviewImportHistoryAndVerification() async throws {
        let model = try XCTUnwrap(cli.model)
        let manager = try XCTUnwrap(cli.purchases)
        let session = try await localStore()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let card = root.appendingPathComponent("Card")
        let library = root.appendingPathComponent("Library")
        for folder in [card, library] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer {
            cli.setMode(.off)
            session.clearTransactions()
            model.importAnotherCard()
            try? FileManager.default.removeItem(at: root)
        }

        let original = card.appendingPathComponent("sample.jpg")
        try Data("fixture".utf8).write(to: original)
        model.hasCompletedOnboarding = true
        model.portableImportReceiptsEnabled = false
        model.selectSourcePath(card.path)
        model.selectPhotosPath(library.path)
        model.selectVideosPath(library.path)
        XCTAssertTrue(model.retainSelectedFolderAccess(.source, url: card, persistBookmark: true))
        XCTAssertTrue(model.retainSelectedFolderAccess(.photos, url: library, persistBookmark: true))
        XCTAssertTrue(model.retainSelectedFolderAccess(.videos, url: library, persistBookmark: true))
        cli.setMode(.readOnly)
        let permissions = try await reply("permissions")
        XCTAssertEqual(permissions["source"] as? Bool, true)
        XCTAssertEqual(permissions["photos"] as? Bool, true)
        let scan = try await reply("scan")
        let inventory = try await idle()["inspection"] as? [String: Any]
        XCTAssertEqual(inventory?["operationID"] as? String, scan["operationID"] as? String)
        XCTAssertEqual((inventory?["counts"] as? [String: Int])?["photo"], 1)
        XCTAssertNil(model.currentSummary)
        XCTAssertTrue(model.jobs.isEmpty)
        cli.setMode(.full)
        model.portableImportReceiptsEnabled = true
        let blocked = try await reply("prepare")
        XCTAssertEqual(blocked["error"] as? String, "use_app")
        model.portableImportReceiptsEnabled = false
        let prepared = try await reply("prepare")
        let job = try XCTUnwrap(prepared["jobID"] as? String, "\(prepared)")
        let ready = try await idle()
        XCTAssertEqual(ready["phase"] as? String, "review")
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
        let entry = try XCTUnwrap((history["jobs"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["jobID"] as? String, job)
        XCTAssertEqual(entry["fromCLI"] as? Bool, true)
        XCTAssertEqual(model.jobs.first?.id, job)
        XCTAssertEqual(model.jobs.first?.importedFiles, 1)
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
