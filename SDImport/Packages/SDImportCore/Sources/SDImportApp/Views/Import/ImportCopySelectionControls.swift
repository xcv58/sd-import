import SDImportCore
import SwiftUI

enum ImportCopySelectionMode: String, CaseIterable {
    case allNew, dates, files

    var title: String {
        switch self {
        case .allNew: L10n.tr("All new files")
        case .dates: L10n.tr("Choose dates")
        case .files: L10n.tr("Choose files")
        }
    }
}

struct ImportCopyChoice {
    let rows: [ImportPreviewRow]

    init(_ rows: [ImportPreviewRow]) {
        self.rows = rows.filter(\.canChooseForCopy)
    }

    var isEmpty: Bool { rows.isEmpty }
    var ids: Set<Int64> { Set(rows.map(\.id)) }
    var hasIncludedFiles: Bool { rows.contains { !$0.isExcludedByFileSelection } }
    var hasExcludedFiles: Bool { rows.contains(where: \.isExcludedByFileSelection) }
    var unitCount: Int { Set(rows.map(\.copyUnitKey)).count }
    var byteCount: Int64 { rows.reduce(0) { $0 + $1.size } }

    var symbol: String {
        switch (hasIncludedFiles, hasExcludedFiles) {
        case (true, true): "minus.square.fill"
        case (true, false): "checkmark.square.fill"
        default: "square"
        }
    }

    var accessibilityValue: String {
        switch (hasIncludedFiles, hasExcludedFiles) {
        case (true, true): L10n.tr("Partially selected")
        case (true, false): L10n.tr("Selected")
        default: L10n.tr("Not selected")
        }
    }
}

struct ImportCopyChoiceButton: View {
    let choice: ImportCopyChoice
    let title: String
    var showsTitle = true
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: choice.symbol)
                    .foregroundStyle(choice.hasIncludedFiles ? Color.accentColor : Color.secondary)
                    .frame(width: 18, height: 20)
                if showsTitle { Text(title) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(choice.isEmpty)
        .accessibilityLabel(title)
        .accessibilityValue(choice.accessibilityValue)
    }
}
