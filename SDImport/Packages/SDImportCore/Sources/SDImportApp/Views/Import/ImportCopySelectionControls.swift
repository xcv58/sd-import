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

    init(_ rows: [ImportPreviewRow], excluding readOnlyFileIDs: Set<Int64> = []) {
        self.rows = rows.filter { $0.canChooseForCopy && !readOnlyFileIDs.contains($0.id) }
    }

    var isEmpty: Bool { rows.isEmpty }
    var ids: Set<Int64> { Set(rows.map(\.id)) }
    var hasIncludedFiles: Bool { rows.contains { !$0.isUncheckedForCopy } }
    var hasExcludedFiles: Bool { rows.contains(where: \.isUncheckedForCopy) }
    var unitCount: Int { Set(rows.map(\.copyUnitKey)).count }
    var byteCount: Int64 { rows.reduce(0) { $0 + $1.size } }
}

struct ImportCopyChoiceToggle: View {
    let choice: ImportCopyChoice
    let title: String
    var showsTitle = true
    let toggle: () -> Void

    var body: some View {
        Group {
            if showsTitle {
                checkbox
            } else {
                checkbox.labelsHidden()
            }
        }
        .toggleStyle(.checkbox)
        .disabled(choice.isEmpty)
        .accessibilityLabel(title)
    }

    private var checkbox: some View {
        Toggle(title, sources: sources, isOn: \.self)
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
