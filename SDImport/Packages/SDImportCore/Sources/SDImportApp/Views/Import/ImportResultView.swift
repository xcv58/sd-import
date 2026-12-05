import SDImportCore
import SwiftUI

struct ImportResultView: View {
    @Environment(\.locale) private var locale
    @EnvironmentObject private var model: AppModel

    let receipt: CompletedImportReceipt
    private var result: ImportResult { receipt.result }
    private var job: ImportJob? { receipt.job }

    private var copiedFiles: [JobFileRecord] {
        receipt.files.filter { $0.copyStatus == .copied }
    }

    private var totals: ImportReceiptTotals {
        ImportReceiptTotals(files: receipt.files)
    }

    private var folderSummaries: [ReceiptFolderSummary] {
        let unitIDBySourcePath = Insta360ClipDetector()
            .unitIDBySourcePath(files: receipt.files)
        let grouped = Dictionary(grouping: copiedFiles) { file in
            file.finalDestinationPath.map {
                URL(fileURLWithPath: $0, isDirectory: false).deletingLastPathComponent().path
            } ?? file.destinationDirectory ?? L10n.tr("Unknown")
        }

        return grouped
            .map { path, files in
                ReceiptFolderSummary(
                    path: path,
                    title: URL(fileURLWithPath: path, isDirectory: true).lastPathComponent,
                    count: Set(files.map { file in
                        unitIDBySourcePath[file.sourcePath] ?? "file:\(file.sourcePath)"
                    }).count
                )
            }
            .sorted { $0.path < $1.path }
    }

    private var primaryDestinationPath: String? {
        folderSummaries.first?.path
    }

    private var copyStatusTitle: String {
        if copiedFiles.isEmpty {
            return L10n.tr("No Copies")
        }
        return totals.failedFiles == 0 ? L10n.tr("Copied") : L10n.tr("Copied with Errors")
    }

    var body: some View {
        let _ = locale
        AppSection(L10n.tr("Copy Receipt"), systemImage: "checkmark.seal") {
            HStack(alignment: .firstTextBaseline) {
                AppStatusLabel(
                    title: copyStatusTitle,
                    systemImage: copyStatusImage,
                    role: copyStatusRole
                )
                    .font(.subheadline)
                Spacer()
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 12)], alignment: .leading, spacing: 12) {
                ReceiptMetric(title: L10n.tr("Copied"), value: "\(totals.copiedFiles)")
                ReceiptMetric(title: L10n.tr("Size"), value: Self.bytes(totals.copiedBytes))
                ReceiptMetric(title: L10n.tr("Skipped"), value: "\(totals.skippedFiles)")
                ReceiptMetric(title: L10n.tr("Failed"), value: "\(totals.failedFiles)")
            }

            if totals.skippedFiles > 0 {
                ImportSkippedFilesSummary(breakdown: totals.skippedBreakdown)
            }

            if let warning = result.portableReceiptWarning {
                AppStatusLabel(
                    title: L10n.portableReceiptWarning(
                        warning, sizeWarning: result.portableReceiptSizeWarning
                    ),
                    systemImage: "exclamationmark.triangle",
                    role: .warning
                )
                    .font(.callout)
            }

            if !folderSummaries.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr("Destinations"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    ForEach(folderSummaries.prefix(4)) { summary in
                        HStack(spacing: 8) {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                                .frame(width: 16)
                            Text(summary.title)
                                .lineLimit(1)
                            Text(L10n.tr("\(summary.count) files"))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .font(.caption)
                        .help(summary.path)
                    }
                }
            }

            if model.shouldOfferSourceEjection(for: result) {
                SourceEjectionControl(
                    sourceName: model.sourceEjectionDisplayName(for: result) ?? L10n.tr("Source Card"),
                    volumeCount: model.sourceEjectionVolumeCount(for: result),
                    isEjected: model.ejectedSourceJobID == result.jobID,
                    isEjecting: model.isEjectingSource,
                    canEject: model.canEjectSource(for: result)
                ) {
                    model.ejectSource(for: result)
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    receiptButtons
                }

                VStack(alignment: .leading, spacing: 8) {
                    receiptButtons
                }
            }
        }
    }

    private var copyStatusRole: AppStatusLabel.Role {
        if totals.failedFiles > 0 {
            return .error
        }
        return copiedFiles.isEmpty ? .neutral : .success
    }

    private var copyStatusImage: String {
        if totals.failedFiles > 0 {
            return "exclamationmark.triangle"
        }
        return copiedFiles.isEmpty ? "minus.circle" : "checkmark.seal"
    }

    private var receiptButtons: some View {
        Group {
            if let summary = model.currentSummary,
               summary.jobID == result.jobID, model.needsRescan(summary.jobID) {
                Button {
                    model.rescanSource(startingAt: summary.mountPath, recoveringJobID: summary.jobID)
                } label: {
                    Label(L10n.tr("Rescan Source"), systemImage: "magnifyingglass")
                }
            }

            Button {
                if let primaryDestinationPath {
                    model.reveal(path: primaryDestinationPath)
                }
            } label: {
                Label(L10n.tr("Reveal Destination"), systemImage: "folder")
            }
            .disabled(primaryDestinationPath == nil)

            Button {
                if let job {
                    model.viewReport(for: job)
                }
            } label: {
                Label(L10n.tr("View Report"), systemImage: "doc.text.magnifyingglass")
            }
            .disabled(job?.summaryMarkdownPath == nil && job?.summaryJSONPath == nil)

            Button {
                model.openImportInHistory(jobID: result.jobID)
            } label: {
                Label(L10n.tr("Open in History"), systemImage: "list.bullet.rectangle")
            }

            if !model.isReviewingScanBothVolume {
                Button {
                    model.importAnotherCard()
                } label: {
                    Label(L10n.tr("Import Another Card"), systemImage: "externaldrive.badge.plus")
                }
            }
        }
    }

    private static func bytes(_ value: Int64) -> String {
        L10n.fileSize(value)
    }
}

struct ImportSkippedFilesSummary: View {
    @Environment(\.locale) private var locale

    let breakdown: ImportSkippedBreakdown

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            count(L10n.tr("Left out by selection"), breakdown.leftOutBySelection)
            count(L10n.tr("Outside the import plan"), breakdown.outsideImportPlan)
            count(L10n.tr("Already present"), breakdown.alreadyPresent)
            count(L10n.tr("Already imported"), breakdown.alreadyImported)
            count(L10n.tr("Other skipped files"), breakdown.other)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func count(_ title: String, _ value: Int) -> some View {
        if value > 0 {
            LabeledContent(title, value: value.formatted(.number.locale(locale)))
        }
    }
}

private struct ReceiptMetric: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3)
                .fontWeight(.semibold)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ReceiptFolderSummary: Identifiable {
    let path: String
    let title: String
    let count: Int

    var id: String { path }
}
