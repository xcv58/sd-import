import Foundation

public struct DiagnosticsReportSnapshot: Sendable {
    public let generatedAt: Date
    public let appVersion: String
    public let appBuild: String
    public let osVersion: String
    public let architecture: String
    public let updateFeedConfigured: Bool
    public let sourcePath: String
    public let photosPath: String
    public let videosPath: String
    public let sourceStatus: String
    public let photosStatus: String
    public let videosStatus: String
    public let autoPromptEnabled: Bool
    public let backgroundPromptServiceStatus: String
    public let backgroundPromptApplicationOwnership: String
    public let backgroundPromptAgentBuild: String?
    public let backgroundPromptAgentLaunchedAt: Date?
    public let backgroundPromptLastHandoffAt: Date?
    public let backgroundPromptLastError: String?
    public let historyRetention: String
    public let statusMessage: String
    public let recoveryFolder: URL?
    public let setupError: String?
    public let crashReportDirectory: String
    public let recentCrashReports: [DiagnosticsCrashReportSummary]
    public let recentJobs: [DiagnosticsJobSummary]
    public let selectedFiles: [DiagnosticsFileSummary]

    public init(
        generatedAt: Date,
        appVersion: String,
        appBuild: String,
        osVersion: String,
        architecture: String,
        updateFeedConfigured: Bool,
        sourcePath: String,
        photosPath: String,
        videosPath: String,
        sourceStatus: String,
        photosStatus: String,
        videosStatus: String,
        autoPromptEnabled: Bool,
        backgroundPromptServiceStatus: String,
        backgroundPromptApplicationOwnership: String,
        backgroundPromptAgentBuild: String?,
        backgroundPromptAgentLaunchedAt: Date?,
        backgroundPromptLastHandoffAt: Date?,
        backgroundPromptLastError: String?,
        historyRetention: String,
        statusMessage: String,
        recoveryFolder: URL? = nil,
        setupError: String?,
        crashReportDirectory: String,
        recentCrashReports: [DiagnosticsCrashReportSummary],
        recentJobs: [DiagnosticsJobSummary],
        selectedFiles: [DiagnosticsFileSummary]
    ) {
        self.generatedAt = generatedAt
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.osVersion = osVersion
        self.architecture = architecture
        self.updateFeedConfigured = updateFeedConfigured
        self.sourcePath = sourcePath
        self.photosPath = photosPath
        self.videosPath = videosPath
        self.sourceStatus = sourceStatus
        self.photosStatus = photosStatus
        self.videosStatus = videosStatus
        self.autoPromptEnabled = autoPromptEnabled
        self.backgroundPromptServiceStatus = backgroundPromptServiceStatus
        self.backgroundPromptApplicationOwnership = backgroundPromptApplicationOwnership
        self.backgroundPromptAgentBuild = backgroundPromptAgentBuild
        self.backgroundPromptAgentLaunchedAt = backgroundPromptAgentLaunchedAt
        self.backgroundPromptLastHandoffAt = backgroundPromptLastHandoffAt
        self.backgroundPromptLastError = backgroundPromptLastError
        self.historyRetention = historyRetention
        self.statusMessage = statusMessage
        self.recoveryFolder = recoveryFolder
        self.setupError = setupError
        self.crashReportDirectory = crashReportDirectory
        self.recentCrashReports = recentCrashReports
        self.recentJobs = recentJobs
        self.selectedFiles = selectedFiles
    }
}

public struct DiagnosticsCrashReportSummary: Sendable {
    public let fileExtension: String
    public let modifiedAt: Date
    public let byteCount: Int64

    public init(fileExtension: String, modifiedAt: Date, byteCount: Int64) {
        self.fileExtension = fileExtension
        self.modifiedAt = modifiedAt
        self.byteCount = byteCount
    }

    public init(candidate: CrashReportCandidate) {
        self.init(
            fileExtension: candidate.url.pathExtension.lowercased(),
            modifiedAt: candidate.modifiedAt,
            byteCount: candidate.byteCount
        )
    }
}

public struct DiagnosticsJobSummary: Sendable {
    public let id: String
    public let createdAt: Date
    public let status: ImportJobStatus
    public let scannedFiles: Int
    public let newFiles: Int
    public let knownFiles: Int
    public let unsupportedFiles: Int
    public let conflictFiles: Int
    public let importedFiles: Int
    public let skippedFiles: Int
    public let failedFiles: Int

    public init(job: ImportJob) {
        self.id = job.id
        self.createdAt = job.createdAt
        self.status = job.status
        self.scannedFiles = job.scannedFiles
        self.newFiles = job.newFiles
        self.knownFiles = job.knownFiles
        self.unsupportedFiles = job.unsupportedFiles
        self.conflictFiles = job.conflictFiles
        self.importedFiles = job.importedFiles
        self.skippedFiles = job.skippedFiles
        self.failedFiles = job.failedFiles
    }
}

public struct DiagnosticsFileSummary: Sendable {
    public let ext: String
    public let mediaKind: MediaKind
    public let decision: FileDecision
    public let copyStatus: CopyStatus
    public let size: Int64
    public let error: String?

    public init(file: JobFileRecord) {
        self.ext = file.ext
        self.mediaKind = file.mediaKind
        self.decision = file.decision
        self.copyStatus = file.copyStatus
        self.size = file.size
        self.error = file.error
    }
}

public enum DiagnosticsReportBuilder {
    public static func markdown(
        snapshot: DiagnosticsReportSnapshot,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        // A folder shown by a picker correction may also be a configured drive or library.
        // The active rescan can still need this folder after Copy Diagnostics changes the status.
        let messages = [snapshot.statusMessage] + snapshot.selectedFiles.compactMap(\.error)
        var recoveryFolders = Set(messages.compactMap(L10n.folderInAccessCorrection))
        if let folder = snapshot.recoveryFolder { recoveryFolders.insert(folder) }
        func pathComponents(for folder: URL) -> [[String]] {
            // Access can be denied before the volume's case-sensitivity can be queried.
            [folder.standardizedFileURL, folder.resolvingSymlinksInPath().standardizedFileURL].map { url in
                url.pathComponents.map { $0.folding(options: .caseInsensitive, locale: nil) }
            }
        }
        let privatePaths = Set(recoveryFolders.flatMap(pathComponents(for:)))
        func displayPath(_ path: String) -> String {
            if !privatePaths.isEmpty, !path.isEmpty {
                let expanded = (path as NSString).expandingTildeInPath
                for components in pathComponents(for: URL(fileURLWithPath: expanded, isDirectory: true)) {
                    if privatePaths.contains(where: { components.starts(with: $0) }) { return "<redacted-path>" }
                }
            }
            return redactedPath(path, homeDirectory: homeDirectory)
        }

        var lines: [String] = [
            "# SD Import Diagnostics",
            "",
            "- generated: `\(isoString(from: snapshot.generatedAt))`",
            "- app: `\(snapshot.appVersion) (\(snapshot.appBuild))`",
            "- macOS: `\(snapshot.osVersion)`",
            "- architecture: `\(snapshot.architecture)`",
            "- update feed configured: `\(snapshot.updateFeedConfigured ? "yes" : "no")`",
            "- prompt on card mount: `\(snapshot.autoPromptEnabled ? "enabled" : "disabled")`",
            "- background helper status: `\(snapshot.backgroundPromptServiceStatus)`",
            "- background helper ownership: `\(snapshot.backgroundPromptApplicationOwnership)`",
            "- background helper build: `\(snapshot.backgroundPromptAgentBuild ?? "not recorded")`",
            "- background helper last launch: `\(optionalISODate(snapshot.backgroundPromptAgentLaunchedAt))`",
            "- background helper last handoff: `\(optionalISODate(snapshot.backgroundPromptLastHandoffAt))`",
            "- history retention: `\(snapshot.historyRetention)`",
            "- status: `\(exportableImportMessage(snapshot.statusMessage))`"
        ]

        if let lastError = snapshot.backgroundPromptLastError, !lastError.isEmpty {
            lines.append("- background helper last error: `\(redactedDiagnosticMessage(lastError, homeDirectory: homeDirectory))`")
        }

        if let setupError = snapshot.setupError, !setupError.isEmpty {
            lines.append("- setup error: `\(setupError)`")
        }

        lines.append(contentsOf: [
            "",
            "## Paths",
            "",
            "- source: `\(displayPath(snapshot.sourcePath))` (\(snapshot.sourceStatus))",
            "- photos: `\(displayPath(snapshot.photosPath))` (\(snapshot.photosStatus))",
            "- videos: `\(displayPath(snapshot.videosPath))` (\(snapshot.videosStatus))",
            "",
            "## Crash Reports",
            "",
            "Automatic crash upload is disabled. Local macOS crash reports are listed by type and date only.",
            "",
            "- crash report folder: `\(displayPath(snapshot.crashReportDirectory))`"
        ])

        if snapshot.recentCrashReports.isEmpty {
            lines.append("No recent SD Import crash reports found.")
        } else {
            lines.append("")
            lines.append("| Modified | Type | Size |")
            lines.append("| --- | --- | ---: |")
            for crashReport in snapshot.recentCrashReports {
                lines.append(
                    "| \(isoString(from: crashReport.modifiedAt)) | \(crashReport.fileExtension.uppercased()) | \(crashReport.byteCount) |"
                )
            }
        }

        lines.append(contentsOf: [
            "",
            "## Recent Jobs",
            ""
        ])

        if snapshot.recentJobs.isEmpty {
            lines.append("No recent jobs loaded.")
        } else {
            lines.append("| Created | Job | Status | Scanned | New | Known | Sidecars | Conflicts | Imported | Skipped | Failed |")
            lines.append("| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
            for job in snapshot.recentJobs {
                lines.append(
                    "| \(isoString(from: job.createdAt)) | `\(job.id)` | \(job.status.rawValue) | \(job.scannedFiles) | \(job.newFiles) | \(job.knownFiles) | \(job.unsupportedFiles) | \(job.conflictFiles) | \(job.importedFiles) | \(job.skippedFiles) | \(job.failedFiles) |"
                )
            }
        }

        lines.append(contentsOf: [
            "",
            "## Selected Job File Summary",
            "",
            "File names and full paths are intentionally omitted."
        ])

        if snapshot.selectedFiles.isEmpty {
            lines.append("")
            lines.append("No selected job files loaded.")
        } else {
            lines.append("")
            lines.append("| Extension | Kind | Decision | Copy Status | Size | Error |")
            lines.append("| --- | --- | --- | --- | ---: | --- |")
            for file in snapshot.selectedFiles {
                let error = file.error.map(exportableImportMessage) ?? ""
                lines.append(
                    "| \(file.ext.uppercased()) | \(file.mediaKind.rawValue) | \(file.decision.databaseValue) | \(file.copyStatus.databaseValue) | \(file.size) | \(error) |"
                )
            }
        }

        lines.append(contentsOf: [
            "",
            "## Privacy Note",
            "",
            "This export excludes media files, file names, and full source/destination paths. Review it before attaching it to a public issue."
        ])

        return lines.joined(separator: "\n") + "\n"
    }

    public static func redactedPath(
        _ path: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let homePath = homeDirectory.path
        if expanded == homePath {
            return "~"
        }
        if expanded.hasPrefix(homePath + "/") {
            return "~/" + String(expanded.dropFirst(homePath.count + 1))
        }
        if expanded.hasPrefix("/Volumes/") {
            let components = expanded.split(separator: "/", omittingEmptySubsequences: true)
            guard components.count > 1 else {
                return "/Volumes/<volume>"
            }
            return "/Volumes/\(components[1])" + (components.count > 2 ? "/..." : "")
        }
        return expanded
    }

    private static func optionalISODate(_ date: Date?) -> String {
        guard let date else {
            return "not recorded"
        }
        return isoString(from: date)
    }

    // Local cleanup warnings include the exact output location. A filename can
    // contain spaces, punctuation or newlines, so omit the whole message.
    // A folder-picker correction can place its path directly after a translated word.
    private static func exportableImportMessage(_ message: String) -> String {
        guard message.contains("/") else { return message }
        if message.range(of: #"(?:^|[\s\p{P}])/"#, options: .regularExpression) != nil
            || L10n.folderInAccessCorrection(message) != nil {
            return "Details omitted (file path)."
        }
        return message
    }

    private static func redactedDiagnosticMessage(_ message: String, homeDirectory: URL) -> String {
        var redacted = message.replacingOccurrences(of: homeDirectory.path, with: "~")
        let patterns = [
            #"/Volumes/[^`\n,;]+?(?=\s+(?:and|or)\s+/(?:Applications|Users|Volumes)/|[,;`]|\n|$)"#,
            #"/Applications/[^`\n]+?\.app"#
        ]
        for pattern in patterns {
            guard let expression = try? NSRegularExpression(pattern: pattern) else {
                continue
            }
            let range = NSRange(redacted.startIndex..<redacted.endIndex, in: redacted)
            redacted = expression.stringByReplacingMatches(
                in: redacted,
                range: range,
                withTemplate: "<redacted-path>"
            )
        }
        return redacted
    }

    private static func isoString(from date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
