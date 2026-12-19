#if SDIMPORT_MAC_APP_STORE
import AppKit
import SDImportCore
import SDImportCommerce
import Combine

enum CLICommand: String, CaseIterable {
    case access, permissions, history, status, scan, verify, prepare, review, `import`, retry, cancel, eject

    var requiresFullAccess: Bool {
        switch self {
        case .access, .permissions, .history, .status, .scan, .verify, .review: false
        case .prepare, .import, .retry, .cancel, .eject: true
        }
    }

    var usage: String {
        switch self {
        case .import: "import <planID>"
        case .cancel: "cancel <operationID>"
        case .status: "status [jobID]"
        case .retry, .verify, .eject: rawValue + " <jobID>"
        default: rawValue
        }
    }

    static func parse(_ arguments: [String]) -> CLICommand? {
        guard let name = arguments.first, let command = Self(rawValue: name) else { return nil }
        switch command {
        case .import, .cancel:
            guard arguments.count == 2, UUID(uuidString: arguments[1]) != nil else { return nil }
        case .status where arguments.count == 1:
            break
        case .status, .retry, .verify, .eject:
            guard arguments.count == 2, (1...128).contains(arguments[1].utf8.count),
                  arguments[1].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                      || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        default:
            guard arguments.count == 1 else { return nil }
        }
        return command
    }
}

/// Owns the app's automation policy. Only the GUI creates a model, opens
/// history, or evaluates StoreKit entitlements and security-scoped bookmarks.
@MainActor final class ImportCLI: ObservableObject {
    enum Mode: String { case off, readOnly, full }

    static let shared = ImportCLI()
    @Published private(set) var mode: Mode = .off
    @Published private(set) var settingsError = false
    private(set) weak var model: AppModel?
    private(set) weak var purchases: PurchaseManager?
    private var listener: DispatchSourceRead?
    private var review: Review?
    private var accepted: (operationID: UUID, jobID: String)?
    private var inspection: CLIInspection?

    // Separate from command-line-overridable UserDefaults and from the
    // shared helper container. Missing or unrecognized settings mean Off.
    static var modeURL: URL? {
#if DEBUG
        if let testDirectory { return testDirectory.appendingPathComponent("cli-access") }
#endif
        return try? DatabasePoolFactory.defaultApplicationSupportDirectory().appendingPathComponent("cli-access")
    }

    static var savedMode: Mode {
        guard let modeURL, let value = try? String(contentsOf: modeURL, encoding: .utf8) else { return .off }
        return Mode(rawValue: value) ?? .off
    }

#if DEBUG
    static let testDirectory: URL? = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        ? nil : FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
#endif

    func makeModel(_ manager: PurchaseManager) -> AppModel {
        let workspace: AppModel
#if DEBUG
        if let directory = Self.testDirectory {
            let defaults = UserDefaults(suiteName: "media.jenny.sdimport.tests.\(directory.lastPathComponent)")!
            workspace = AppModel(purchaseManager: manager, defaults: defaults, startsBootstrap: false)
            workspace.bootstrap(at: directory, startsBackgroundServices: false)
        } else {
            workspace = AppModel(purchaseManager: manager)
        }
#else
        workspace = AppModel(purchaseManager: manager)
#endif
        model = workspace
        purchases = manager
        apply(Self.savedMode)
        return workspace
    }

    func setMode(_ selection: Mode) {
        apply(selection, persist: true)
    }

    private func apply(_ selection: Mode, persist: Bool = false) {
        review = nil
        inspection?.cancel()
        inspection = nil
        do {
            // A failed listener start must not enable access on the next launch.
            if selection != .off, listener == nil {
                listener = try CLITransport.listen()
            }
            if persist {
                guard let url = Self.modeURL else { throw CLITransport.Failure.unavailable }
                try Data(selection.rawValue.utf8).write(to: url, options: .atomic)
            }
            mode = selection
            settingsError = false
        } catch {
            // Never quit the GUI or interrupt an import on transport failure.
            settingsError = true
            mode = .off
        }
    }

    private struct Review {
        let id = UUID().uuidString
        let expires = ContinuousClock.now.advanced(by: .seconds(300))
        let jobID: String
        let draft: ImportDraft
        let rows: [ImportPreviewRow]

        @MainActor func matches(_ model: AppModel) -> Bool {
            expires > .now && model.currentSummary?.jobID == jobID
                && model.currentImportDraft == draft && model.previewRows == rows
        }
    }

    private func history(_ job: ImportJob) -> [String: Any] {
        ["jobID": job.id, "status": job.status.rawValue, "copied": job.importedFiles,
         "failed": job.failedFiles, "skipped": job.skippedFiles, "fromCLI": job.fromCLI == true,
         "createdAt": job.createdAt.ISO8601Format(), "canRetry": job.canRetryImport]
    }

    private func status(_ model: AppModel) -> [String: Any] {
        let totals = model.currentImportCounts
        var result: [String: Any] = [
            "phase": model.importUIPhase.rawValue,
            "busy": model.importAttempt != nil || inspection?.running == true,
            "copied": totals.copied,
            "failed": totals.failed
        ]
        result["jobID"] = model.currentSummary?.jobID
        result["failedOperation"] = model.importFailure?.operation.rawValue
        result["ejectedJobID"] = model.ejectedSourceJobID
        if let attempt = model.importAttempt, accepted?.operationID == attempt.id {
            result["operationID"] = attempt.id.uuidString
            result["jobID"] = accepted?.jobID
            result["cancelling"] = attempt.cancellationRequested
        }
        if let progress = model.importProgress {
            result["totalBytes"] = progress.totalBytes
            result["processedBytes"] = progress.processedBytes
        }
        result["inspection"] = inspection?.report
        return result
    }

    func handle(_ args: [String]) -> Data {
        func fail(_ code: String) -> Data { CLITransport.json(["error": code]) }
        guard mode != .off, Self.savedMode == mode else { return fail("disabled") }
        guard let command = CLICommand.parse(args) else { return fail("invalid_request") }
        guard !command.requiresFullAccess || mode == .full else { return fail("read_only") }
        guard let model, model.setupError == nil, let purchases else { return fail("unavailable") }
        if model.isHistoryLoading {
            switch command {
            case .history, .verify, .retry: return fail("loading")
            case .status where args.count == 2: return fail("loading")
            default: break
            }
        }

        func acceptedAttempt(_ jobID: String) -> Data {
            guard let id = model.importAttempt?.id else { return fail("plan_stale") }
            accepted = (id, jobID)
            inspection = nil
            review = nil
            return CLITransport.json(["accepted": true, "operationID": id.uuidString, "jobID": jobID])
        }

        switch command {
        case .access:
            return CLITransport.json([
                "mode": mode.rawValue, "hostPID": getpid(),
                "canStartImport": purchases.canStartImport, "hasLifetimeUnlock": purchases.hasLifetimeUnlock,
                "hasActiveTrial": purchases.hasActiveTrial, "storeBusy": purchases.isPerformingStoreOperation
            ])
        case .permissions:
            model.validatePaths()
            return CLITransport.json([
                "source": model.sourceValidation.isUsable && !model.sourceNeedsAccess,
                "photos": model.photosValidation.isUsable && !model.destinationNeedsAccess(model.photosValidation),
                "videos": model.videosValidation.isUsable && !model.destinationNeedsAccess(model.videosValidation)
            ])
        case .history:
            return CLITransport.json(["jobs": model.jobs.map(history), "limit": 100])
        case .status:
            if args.count == 1 { return CLITransport.json(status(model)) }
            guard let job = model.jobs.first(where: { $0.id == args[1] }) else { return fail("job_not_found") }
            return CLITransport.json(history(job))
        case .cancel:
            if let inspection, inspection.running, inspection.id.uuidString == args[1] {
                inspection.cancel()
            } else {
                guard let attempt = model.importAttempt, attempt.id == accepted?.operationID,
                      attempt.id.uuidString == args[1], attempt.operation != .eject else { return fail("operation_stale") }
                model.cancelImport()
            }
            return CLITransport.json(["accepted": true, "operationID": args[1]])
        default: break
        }

        guard model.importAttempt == nil, inspection?.running != true else { return fail("busy") }
        guard model.cliWorkspaceAvailable else { return fail("use_app") }
        if command == .eject {
            guard let result = model.currentResult, model.importUIPhase == .completed, result.jobID == args[1],
                  result.importedFiles > 0, result.failedFiles == 0, model.canEjectSource(for: result) else {
                return fail("cannot_eject")
            }
            model.ejectSource(for: result)
            return acceptedAttempt(result.jobID)
        }

        model.validatePaths()
        guard model.sourceValidation.isUsable, !model.sourceNeedsAccess else { return fail("permission_required") }
        let source = URL(fileURLWithPath: model.sourceValidation.expandedPath, isDirectory: true)
        var historyJob: ImportJob?
        if command == .verify || command == .retry {
            guard let job = model.jobs.first(where: { $0.id == args[1] }) else { return fail("job_not_found") }
            guard job.mountPath == source.path else { return fail("source_changed") }
            if let recorded = job.volumeUUID,
               let current = try? source.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
               !MountHandoffVolumeIdentity.matchesCurrentVolume(expectedUUID: recorded, currentUUID: current) {
                return fail("source_changed")
            }
            historyJob = job
        }
        switch command {
        case .scan, .verify:
            let work: CLIInspection.Work
            if let job = historyJob {
                do {
                    guard let fetch = try model.cliCopyRecords(for: job.id) else { return fail("no_copies") }
                    work = .verify(source, fetch)
                } catch {
                    return fail("unavailable")
                }
            } else {
                work = .scan(source)
            }
            let operation = CLIInspection(work, access: model.cliFolderAccesses(verifying: historyJob?.id))
            inspection = operation
            return CLITransport.json(["accepted": true, "operationID": operation.id.uuidString])
        case .prepare, .retry:
            guard !model.portableImportReceiptsEnabled else { return fail("use_app") }
            let retry = historyJob
            switch model.importUIPhase {
            case .source: break
            case .review:
                // A duplicate-only CLI review can be refreshed after new media arrives.
                guard retry == nil, model.currentSummary?.jobID == accepted?.jobID,
                      model.canRefreshDuplicateReview else { return fail("use_app") }
            case .cancelled where retry == nil && model.canRestartCancelledPreparation(jobID: accepted?.jobID):
                break
            case .failed, .cancelled, .completed:
                guard model.currentSummary == nil || model.currentSummary?.jobID == retry?.id
                    || model.currentResult?.failedFiles == 0 else { return fail("use_app") }
            default: return fail("use_app")
            }
            guard let id = model.prepareFromCLI(retrying: retry) else { return fail("use_app") }
            return acceptedAttempt(id)
        case .review:
            guard model.importUIPhase == .review, let job = model.currentSummary else { return fail("no_review") }
            guard job.mountPath == source.path else { return fail("source_changed") }
            let ready = model.canImportPlannedFiles && !model.portableImportReceiptsEnabled
            var result: [String: Any] = [
                "jobID": job.jobID, "copyFiles": model.previewTotals.copyFiles,
                "copyBytes": model.previewTotals.copyBytes, "skipped": model.previewTotals.skippedFiles,
                "known": model.previewTotals.knownFiles, "scanned": job.scannedFiles,
                "blocking": model.previewRows.filter { $0.disposition.attention == .blocking }.count,
                "ready": ready, "canStartImport": purchases.canStartImport
            ]
            if mode == .full && ready {
                if review?.matches(model) != true {
                    review = Review(jobID: job.jobID, draft: model.currentImportDraft, rows: model.previewRows)
                }
                result["planID"] = review?.id
            }
            return CLITransport.json(result)
        case .import:
            guard model.importUIPhase == .review, let plan = review, args[1] == plan.id,
                  model.currentSummary?.mountPath == source.path, plan.matches(model), model.canImportPlannedFiles else { return fail("plan_stale") }
            guard !model.portableImportReceiptsEnabled else { return fail("use_app") }
            guard purchases.canStartImport else { return fail(purchases.isPerformingStoreOperation ? "store_busy" : "purchase_required") }
            review = nil
            model.importCurrentJob(fromCLI: true)
            return acceptedAttempt(plan.jobID)
        default: return fail("invalid_request")
        }
    }
}
#endif
