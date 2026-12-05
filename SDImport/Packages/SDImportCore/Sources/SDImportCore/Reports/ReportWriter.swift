import Foundation

public struct ReportPaths: Hashable, Codable, Sendable {
    public let jsonURL: URL
    public let markdownURL: URL
}

public struct ReportWriter {
    private let fileManager: FileManager
    private let encoder: JSONEncoder

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601
    }

    public func writeReport(
        summary: ScanSummary,
        files: [JobFileRecord],
        baseURL: URL
    ) throws -> ReportPaths {
        try fileManager.createDirectory(
            at: baseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let jsonURL = baseURL.appendingPathExtension("json")
        let markdownURL = baseURL.appendingPathExtension("md")

        let payload = ImportReport(summary: summary, files: files)
        let data = try encoder.encode(payload)
        try data.write(to: jsonURL, options: .atomic)
        try markdown(summary: summary, files: files).write(to: markdownURL, atomically: true, encoding: .utf8)

        return ReportPaths(jsonURL: jsonURL, markdownURL: markdownURL)
    }

    public func rewriteReports(jobID: String, jobRepository: JobRepository) throws {
        guard let (job, finalization) = try jobRepository.fetchJobForRecovery(id: jobID) else {
            throw SDImportError.jobNotFound(jobID)
        }
        guard let reportPath = job.summaryMarkdownPath ?? job.summaryJSONPath else { return }
        let files = try jobRepository.fetchJobFiles(jobID: jobID)

        let summary = ScanSummary(
            jobID: job.id,
            mountPath: job.mountPath,
            volumeName: job.volumeName,
            volumeUUID: job.volumeUUID,
            location: job.location,
            scannedFiles: job.scannedFiles,
            newFiles: job.newFiles,
            knownFiles: job.knownFiles,
            unsupportedFiles: job.unsupportedFiles,
            conflictFiles: job.conflictFiles
        )
        let baseURL = URL(fileURLWithPath: reportPath, isDirectory: false).deletingPathExtension()
        _ = try writeReport(summary: summary, files: files, baseURL: baseURL)
        if finalization == .reports {
            // If the acknowledgment fails, startup can rewrite both reports safely.
            try? jobRepository.finishRecoveryReports(jobID: jobID)
        }
    }

    private func markdown(summary: ScanSummary, files: [JobFileRecord]) -> String {
        let receiptTotals = ImportReceiptTotals(files: files)
        var lines: [String] = [
            "# SD Import Report \(summary.jobID)",
            "",
            "- mount: `\(summary.mountPath)`",
            "- volume: `\(summary.volumeName ?? "")`",
            "- location: `\(summary.location)`",
            "- scanned: `\(summary.scannedFiles)`",
            "- new: `\(summary.newFiles)`",
            "- known: `\(summary.knownFiles)`",
            "- unsupported: `\(summary.unsupportedFiles)`",
            "- conflicts: `\(summary.conflictFiles)`",
            "- copied: `\(receiptTotals.copiedFiles)`",
            "- skipped: `\(receiptTotals.skippedFiles)`",
            "- failed: `\(receiptTotals.failedFiles)`",
            "",
            "## New Files",
            ""
        ]

        for unit in reportUnits(files: files) where unit.contains(where: { $0.decision == .new }) {
            if unit.count == 1, let file = unit.first {
                lines.append("- `\(file.sourcePath)` -> `\(file.finalDestinationPath ?? file.plannedDestinationPath ?? file.destinationDirectory ?? "")` (\(copyStatusDetail(file)))")
            } else {
                lines.append("- Insta360 recording (\(unit.count) companion files)")
                for file in unit {
                    lines.append("  - `\(file.filename)` -> `\(file.finalDestinationPath ?? file.plannedDestinationPath ?? file.destinationDirectory ?? "")` (\(copyStatusDetail(file)))")
                }
            }
        }

        lines.append("")
        lines.append("## Copied Files")
        lines.append("")

        let copiedUnits = reportUnits(files: files).filter {
            $0.contains(where: { $0.copyStatus == .copied })
        }
        if copiedUnits.isEmpty {
            lines.append("- none")
        } else {
            for unit in copiedUnits {
                let copiedMembers = unit.filter { $0.copyStatus == .copied }
                if unit.count == 1, let file = copiedMembers.first {
                    lines.append("- `\(file.filename)` -> `\(file.finalDestinationPath ?? file.plannedDestinationPath ?? "")` (Copied, \(Self.bytes(file.size)))")
                } else {
                    let copiedBytes = copiedMembers.reduce(Int64(0)) { $0 + $1.size }
                    lines.append("- Insta360 recording (Copied, \(Self.bytes(copiedBytes)))")
                    for file in copiedMembers {
                        lines.append("  - `\(file.filename)` -> `\(file.finalDestinationPath ?? file.plannedDestinationPath ?? "")`")
                    }
                }
            }
        }

        lines.append("")
        let failedFiles = files.filter { $0.copyStatus == .failed }
        if !failedFiles.isEmpty {
            lines.append("## Failed Files")
            lines.append("")
            for file in failedFiles {
                let detail = file.error.map { " — \($0)" } ?? ""
                lines.append("- `\(file.sourcePath)`\(detail)")
            }
            lines.append("")
        }
        lines.append("## Conflicts")
        lines.append("")

        let conflictUnits = reportUnits(files: files).filter {
            $0.contains(where: { $0.decision == .conflict })
        }
        if conflictUnits.isEmpty {
            lines.append("- none")
        } else {
            for unit in conflictUnits {
                if unit.count == 1, let file = unit.first {
                    lines.append("- `\(file.sourcePath)` (\(file.error ?? "conflict"))")
                } else {
                    lines.append("- Insta360 recording (Conflict)")
                    for file in unit {
                        let detail = file.error
                            ?? (file.decision == .conflict ? "conflict" : file.copyStatus.databaseValue)
                        lines.append("  - `\(file.filename)` (\(detail))")
                    }
                }
            }
        }

        return lines.joined(separator: "\n")
    }

    private func reportUnits(files: [JobFileRecord]) -> [[JobFileRecord]] {
        RecordingPresentation.units(files: files).map(\.files)
    }

    private func copyStatusDetail(_ file: JobFileRecord) -> String {
        let status = file.copyStatus.databaseValue
        guard file.decision == .new, file.copyStatus == .pending, let reason = file.error else { return status }
        return "\(status) — \(L10n.storedMessage(reason))"
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}
