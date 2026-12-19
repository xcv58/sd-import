#if SDIMPORT_MAC_APP_STORE
import Foundation
import SDImportCore

/// Long reads have an operation ID and are polled with status. They never
/// create scan jobs, touch portable receipts, or change GUI selections.
@MainActor final class CLIInspection {
    enum Work: Sendable {
        case scan(URL)
        case verify(URL, @Sendable () throws -> [JobFileRecord])
    }

    let id = UUID()
    private var task: Task<[String: Int], Error>?
    private(set) var report: [String: Any] = [:]
    var running: Bool { task != nil }

    init(_ work: Work, access: [SecurityScopedResourceAccess]) {
        let task = Task.detached(priority: .utility) {
            defer { withExtendedLifetime(access) {} }
            switch work {
            case .scan(let source):
                return try Self.inventory(source)
            case .verify(let source, let fetch):
                let files = try fetch()
                guard !files.isEmpty else { throw CocoaError(.fileReadUnknown) }
                return try Self.verify(source, files, access: access)
            }
        }
        self.task = task
        report = ["operationID": id.uuidString, "state": "running"]
        Task { [weak self] in
            let result = await task.result
            guard let self else { return }
            self.task = nil
            if task.isCancelled {
                report["state"] = "cancelled"
            } else {
                switch result {
                case .success(let counts):
                    report["state"] = "completed"
                    report["counts"] = counts
                case .failure:
                    report["state"] = "failed"
                    report["error"] = "inspection_failed"
                }
            }
        }
    }

    func cancel() { task?.cancel() }

    nonisolated private static func inventory(_ source: URL) throws -> [String: Int] {
        var failed = false
        guard let enumerator = FileManager.default.enumerator(
            at: source, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles], errorHandler: { _, _ in failed = true; return false }
        ) else { throw CocoaError(.fileReadUnknown) }
        let classifier = MediaClassifier()
        var counts = ["photo": 0, "video": 0, "unsupported": 0]
        for case let file as URL in enumerator {
            try Task.checkCancellation()
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  !classifier.shouldIgnore(filename: file.lastPathComponent) else { continue }
            counts[classifier.classify(url: file).rawValue, default: 0] += 1
        }
        if failed { throw CocoaError(.fileReadUnknown) }
        return counts
    }

    nonisolated private static func verify(
        _ source: URL, _ files: [JobFileRecord], access: [SecurityScopedResourceAccess]
    ) throws -> [String: Int] {
        let sourceRoot = source.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let roots = access.map { $0.url.standardizedFileURL.resolvingSymlinksInPath().pathComponents }
        var verified = 0
        var mismatched = 0
        var unavailable = 0
        for file in files {
            try Task.checkCancellation()
            let original = URL(fileURLWithPath: file.sourcePath)
            guard let path = file.finalDestinationPath,
                  original.resolvingSymlinksInPath().pathComponents.starts(with: sourceRoot) else {
                unavailable += 1
                continue
            }
            let copy = URL(fileURLWithPath: path)
            let components = copy.resolvingSymlinksInPath().pathComponents
            guard roots.contains(where: { components.starts(with: $0) }) else {
                unavailable += 1
                continue
            }
            do {
                if try CopyEngine.verifyCopy(source: original, destination: copy, expectedSize: file.size) {
                    verified += 1
                } else {
                    mismatched += 1
                }
            } catch {
                unavailable += 1
            }
        }
        return ["verified": verified, "mismatched": mismatched, "unavailable": unavailable]
    }
}
#endif
