import SDImportCore
import SwiftUI

enum ImportCopySelectionMode: String, CaseIterable {
    case allNew, files

    var title: String {
        switch self {
        case .allNew: L10n.tr("All new files")
        case .files: L10n.tr("Choose files")
        }
    }
}

struct ImportCopyChoice {
    let rows: [ImportPreviewRow]

    init(_ rows: [ImportPreviewRow], excluding readOnlyFileIDs: Set<Int64> = []) {
        self.rows = rows.filter { $0.canChooseForCopy && !readOnlyFileIDs.contains($0.id) }
    }

    var isEmpty: Bool { rows.isEmpty }
    var ids: Set<Int64> { Set(rows.map(\.id)) }
    var hasIncludedFiles: Bool { rows.contains { !$0.isUncheckedForCopy } }
    var hasExcludedFiles: Bool { rows.contains(where: \.isUncheckedForCopy) }
    var unitCount: Int { Set(rows.map(\.copyUnitKey)).count }
    var includedUnitCount: Int { Set(rows.lazy.filter { !$0.isUncheckedForCopy }.map(\.copyUnitKey)).count }
    var byteCount: Int64 { rows.reduce(0) { $0 + $1.size } }
}

struct ImportCopyDateHeader: View {
    let date: String
    let choice: ImportCopyChoice
    let isCollapsed: Bool
    let isSelectionEnabled: Bool
    let toggleCopy: () -> Void
    let toggleDisclosure: () -> Void

    private var summary: String {
        let total = choice.unitCount
        if choice.hasExcludedFiles {
            return L10n.tr("\(choice.includedUnitCount) of \(total)")
        }
        let files = total == 1 ? L10n.tr("1 file") : L10n.tr("\(total) files")
        return L10n.tr("\(files) · \(L10n.fileSize(choice.byteCount))")
    }

    var body: some View {
        HStack(spacing: 8) {
            if !choice.isEmpty {
                ImportCopyChoiceToggle(choice: choice, title: L10n.tr("Copy \(date)"), toggle: toggleCopy)
                    .disabled(!isSelectionEnabled)
                    .accessibilityIdentifier("import.review.choose-date.\(date)")
            }
            Button(action: toggleDisclosure) {
                HStack(spacing: 6) {
                    Image(systemName: isCollapsed ? "chevron.forward" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text(date)
                    Spacer(minLength: 8)
                    if !choice.isEmpty {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isCollapsed ? L10n.tr("Expand \(date)") : L10n.tr("Collapse \(date)"))
            .accessibilityValue(choice.isEmpty ? "" : summary)
            .accessibilityIdentifier("import.review.date-disclosure.\(date)")
        }
        .padding(.horizontal, 8)
        .background(.fill.tertiary)
    }
}

struct ImportCopyChoiceToggle: View {
    let choice: ImportCopyChoice
    let title: String
    let toggle: () -> Void

    var body: some View {
        Toggle(title, sources: sources, isOn: \.self)
            .labelsHidden()
            .toggleStyle(.checkbox)
            .disabled(choice.isEmpty)
            .accessibilityLabel(title)
    }

    private var sources: [Binding<Bool>] {
        let states = choice.hasIncludedFiles && choice.hasExcludedFiles
            ? [false, true] : [choice.hasIncludedFiles]
        // Represent the group's mixed state with two bindings. Only the binding
        // that changes invokes the batch action, regardless of the group's size.
        return states.map { state in
            Binding(get: { state }, set: { newValue in
                if newValue != state { toggle() }
            })
        }
    }
}
