import Foundation
import Testing

@testable import SDImportCore

@Suite("DiagnosticsReportBuilder")
struct DiagnosticsReportBuilderTests {
    @Test("redacts home and volume paths")
    func redactsHomeAndVolumePaths() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)

        #expect(
            DiagnosticsReportBuilder.redactedPath(
                "/Users/tester/Pictures/Photos",
                homeDirectory: home
            ) == "~/Pictures/Photos"
        )
        #expect(
            DiagnosticsReportBuilder.redactedPath(
                "/Volumes/SONY_CARD/DCIM/100MSDCF",
                homeDirectory: home
            ) == "/Volumes/SONY_CARD/..."
        )
    }

    private func snapshot(
        status: String, fileError: String, recoveryFolder: URL? = nil,
        sourcePath: String = "/Volumes/CARD/DCIM/100MEDIA",
        photosPath: String = "/Users/tester/Pictures/Photos", videosPath: String = "/Users/tester/Movies/Footage"
    ) -> DiagnosticsReportSnapshot {
        DiagnosticsReportSnapshot(
            generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            appVersion: "1.16",
            appBuild: "16",
            osVersion: "macOS 14.6",
            architecture: "arm64",
            updateFeedConfigured: true,
            sourcePath: sourcePath,
            photosPath: photosPath,
            videosPath: videosPath,
            sourceStatus: "Ready",
            photosStatus: "Ready",
            videosStatus: "Ready",
            autoPromptEnabled: true,
            backgroundPromptServiceStatus: "enabled",
            backgroundPromptApplicationOwnership: "current installed copy",
            backgroundPromptAgentBuild: "44",
            backgroundPromptAgentLaunchedAt: Date(timeIntervalSince1970: 1_700_000_050),
            backgroundPromptLastHandoffAt: Date(timeIntervalSince1970: 1_700_000_075),
            backgroundPromptLastError: "Could not read /Volumes/CARD/private and /Applications/SD Import.app",
            historyRetention: "90 days",
            statusMessage: status,
            recoveryFolder: recoveryFolder,
            setupError: nil,
            crashReportDirectory: "/Users/tester/Library/Logs/DiagnosticReports",
            recentCrashReports: [
                DiagnosticsCrashReportSummary(
                    fileExtension: "ips",
                    modifiedAt: Date(timeIntervalSince1970: 1_700_000_100),
                    byteCount: 4096
                )
            ],
            recentJobs: [],
            selectedFiles: [
                DiagnosticsFileSummary(
                    file: JobFileRecord(
                        id: 1,
                        jobID: "job-1",
                        sourcePath: "/Volumes/CARD/DCIM/100MEDIA/PRIVATE_NAME.CR3",
                        relativePath: "DCIM/100MEDIA/PRIVATE_NAME.CR3",
                        filename: "PRIVATE_NAME.CR3",
                        ext: ".CR3",
                        size: 2048,
                        modificationDateString: "2024-07-15T10:00:00",
                        mediaKind: .photo,
                        fingerprint: "fingerprint",
                        captureDate: "2024-07-15",
                        decision: .new,
                        destinationDirectory: "/Users/tester/Pictures/Photos",
                        plannedDestinationPath: "/Users/tester/Pictures/Photos/PRIVATE_NAME.CR3",
                        copyStatus: .failed,
                        error: fileError
                    )
                )
            ]
        )
    }

    @Test("diagnostics report excludes file names and source paths")
    func diagnosticsReportExcludesFileNamesAndSourcePaths() {
        let report = DiagnosticsReportBuilder.markdown(
            snapshot: snapshot(status: "Importing at 10 MB/s", fileError: "source file missing"),
            homeDirectory: URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        )

        #expect(report.contains(".CR3"))
        #expect(report.contains("source file missing"))
        #expect(report.contains("Importing at 10 MB/s"))
        #expect(report.contains("## Crash Reports"))
        #expect(report.contains("~/Library/Logs/DiagnosticReports"))
        #expect(report.contains("IPS"))
        #expect(report.contains("background helper status: `enabled`"))
        #expect(report.contains("background helper ownership: `current installed copy`"))
        #expect(report.contains("background helper build: `44`"))
        #expect(report.contains("background helper last launch: `2023-11-14T22:14:10Z`"))
        #expect(report.contains("background helper last handoff: `2023-11-14T22:14:35Z`"))
        #expect(
            report.contains(
                "background helper last error: `Could not read <redacted-path> and <redacted-path>`"
            )
        )
        #expect(!report.contains("PRIVATE_NAME"))
        #expect(!report.contains("/Users/tester"))
        #expect(!report.contains("/Volumes/CARD/DCIM"))
    }

    @Test("diagnostics omit cleanup paths from both live status and file history")
    func omitsCleanupPaths() {
        let output = URL(fileURLWithPath: "/Users/tester/Pictures/My Shoot/unfinished movie.mov")
        let recovery = URL(fileURLWithPath: "/Volumes/Backup/SD Import Recovery 1/conflicting\nedit.mov")
        let status = L10n.tr("Import cancelled. \(SDImportError.partialCopyMayRemain(output).localizedDescription)")
        let detail = SDImportError.copyPreservedAt(recovery).localizedDescription
        #expect(status.contains(output.path))
        #expect(detail.contains(recovery.path))

        let report = DiagnosticsReportBuilder.markdown(snapshot: snapshot(status: status, fileError: detail))
        #expect(!report.contains("unfinished movie.mov"))
        #expect(!report.contains("SD Import Recovery"))
        #expect(!report.contains("edit.mov"))
    }

    @Test("diagnostics omit the unconfirmed file path in every supported language", arguments: L10n.supportedLanguages)
    func omitsUnconfirmedPaths(language: String) {
        let path = "/Volumes/Camera/Private Shoot/unfinished.mov"
        let warning = L10n.tr("The import stopped before this file was confirmed. Review the file at \(path).",
                              language: language)
        #expect(warning.contains(path))
        let report = DiagnosticsReportBuilder.markdown(snapshot: snapshot(status: warning, fileError: warning))
        #expect(!report.contains("Private Shoot"))
        #expect(!report.contains("unfinished.mov"))
    }

    @Test("diagnostics hide wrong-folder corrections and keep transfer rates in every supported language",
          arguments: L10n.supportedLanguages)
    func omitsFolderPickerCorrection(language: String) {
        let folder = "/Volumes/Backup/Private Shoot\nRecovery Folder"
        let correction = L10n.tr("Choose \(folder) to restore access.", language: language)
        #expect(correction.contains(folder))
        let report = DiagnosticsReportBuilder.markdown(snapshot: snapshot(status: correction, fileError: correction))
        #expect(report.contains("- status: `Details omitted (file path).`"))
        #expect(!report.contains("Private Shoot"))
        #expect(!report.contains("Recovery Folder"))

        let speed = "10 MB"
        let progress = L10n.tr("Importing \(42)% at \(speed)/s", language: language)
        let progressReport = DiagnosticsReportBuilder.markdown(snapshot: snapshot(status: progress, fileError: "I/O error"))
        #expect(progressReport.contains(progress))
        #expect(progressReport.contains("I/O error"))
    }

    @Test("a blocked folder and its subfolders stay private throughout repeated diagnostics exports",
          arguments: L10n.supportedLanguages, ["/Users/Shared/Client Archive", "/Volumes/Client Drive"])
    func omitsConfiguredRecoveryFolder(language: String, path: String) {
        let correction = L10n.tr("Choose \(path) to restore access.", language: language)
        let copied = L10n.tr("Diagnostics copied", language: language)
        let activeFolder = URL(fileURLWithPath: path, isDirectory: true)
        func report(status: String, fileError: String = "", recoveryFolder: URL? = nil) -> String {
            DiagnosticsReportBuilder.markdown(snapshot: snapshot(
                status: status, fileError: fileError, recoveryFolder: recoveryFolder,
                sourcePath: "/Volumes/Other Card/DCIM", photosPath: path, videosPath: path.uppercased() + "/Movies"
            ))
        }
        for output in [report(status: correction), report(status: copied, recoveryFolder: activeFolder),
                       report(status: copied, fileError: correction)] {
            #expect(!output.contains(path))
            #expect(output.contains("- photos: `<redacted-path>` (Ready)"))
            #expect(output.contains("- videos: `<redacted-path>` (Ready)"))
            #expect(output.contains("- source: `/Volumes/Other Card/...` (Ready)"))
        }
    }

    @Test("diagnostics conceal a configured alias for the blocked folder and preserve a similarly named sibling")
    func omitsAliasForRecoveryFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let blocked = root.appendingPathComponent("Shoot", isDirectory: true)
        let alias = root.appendingPathComponent("Current", isDirectory: true)
        let sibling = root.appendingPathComponent("Shoot Archive", isDirectory: true)
        try fm.createDirectory(at: blocked, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createSymbolicLink(at: alias, withDestinationURL: blocked)
        let output = DiagnosticsReportBuilder.markdown(snapshot: snapshot(
            status: "Diagnostics copied", fileError: "", recoveryFolder: blocked,
            photosPath: alias.path, videosPath: sibling.path
        ))
        #expect(output.contains("- photos: `<redacted-path>` (Ready)"))
        #expect(output.contains("- videos: `\(DiagnosticsReportBuilder.redactedPath(sibling.path))` (Ready)"))
    }
}
