import AppKit
import SDImportCore
import SwiftUI

struct ImportFileBrowser: View {
    struct SourceFilter {
        let selection: Binding<UUID?>
        let options: [UUID?]
        let title: (UUID?) -> String
    }

    struct CopySelection {
        let hasExclusions: Bool
        let isEnabled: Bool
        let change: (Set<Int64>, ImportFileSelectionChange) -> Void
        let applyCustomSelection: (Bool) -> Void
        var readOnlyFileIDs: Set<Int64> = []
    }

    struct Selection {
        var filter: ImportPreviewFileFilter?
        var pinnedFilter: ImportPreviewFileFilter?
        var page = 0
        var rowID: Int64?
        var collapsedDates: Set<String> = []

        func activeFilter(copyCount: Int) -> ImportPreviewFileFilter {
            filter ?? pinnedFilter ?? (copyCount == 0 ? .skipped : .copy)
        }

        mutating func keepCurrentFilter(copyCount: Int) {
            if filter == nil {
                pinnedFilter = activeFilter(copyCount: copyCount)
            }
        }

        mutating func selectFilter(_ filter: ImportPreviewFileFilter) {
            self.filter = filter
            page = 0
            rowID = nil
        }
    }

    enum ScrollTarget {
        case files
        case plan
    }

    @Environment(\.locale) private var locale
    @AppStorage("SDImport.importPreviewMode") private var previewMode = ImportPreviewMode.grid
    @StateObject private var thumbnailProvider = ImportThumbnailProvider()
    @FocusState private var focusedFileID: Int64?
    @State private var copyMode: ImportCopySelectionMode = .allNew

    @Binding var selection: Selection
    let rows: [ImportPreviewRow]
    let copyCount: Int
    let reimportAction: (ImportPreviewRow) -> ((Set<Int64>, Bool) -> Void)?
    let showQuickLook: (ImportPreviewRow) -> Void
    var sourceNames: [Int64: String] = [:]
    var sourceFilter: SourceFilter?
    var copySelection: CopySelection?
    var showsFileDetails: Binding<Bool>?
    var scrollToFiles: () -> Void = {}

    private let filePageSize = 100

    private var isChoosingFiles: Bool { copySelection != nil && copyMode == .files }

    private func copyChoice(for rows: [ImportPreviewRow]) -> ImportCopyChoice {
        ImportCopyChoice(rows, excluding: copySelection?.readOnlyFileIDs ?? [])
    }

    private var fileFilter: ImportPreviewFileFilter {
        selection.activeFilter(copyCount: copyCount)
    }

    private var copyItems: [ImportPreviewVisualItem] {
        visualItems(splitSidecars: true).filter { $0.rows.contains(where: \.canChooseForCopy) }
    }

    private var copyItemsByDate: [String: [ImportPreviewVisualItem]] {
        Dictionary(grouping: copyItems, by: \.reviewDate)
    }

    private struct FilePage {
        enum Entry {
            case file(ImportPreviewVisualItem)
            case collapsedDate(String)

            var date: String {
                switch self {
                case .file(let item): item.reviewDate
                case .collapsedDate(let date): date
                }
            }

            var visualItem: ImportPreviewVisualItem? {
                if case .file(let item) = self { return item }
                return nil
            }
        }

        let entries: ArraySlice<Entry>
        let index: Int
        let pageCount: Int
        let itemCount: Int

        init(entries: [Entry], requestedIndex: Int, pageSize: Int) {
            itemCount = entries.count
            pageCount = max(1, (itemCount + pageSize - 1) / pageSize)
            index = min(requestedIndex, pageCount - 1)
            let start = index * pageSize
            self.entries = entries[start..<min(start + pageSize, itemCount)]
        }

        var items: [ImportPreviewVisualItem] { entries.compactMap(\.visualItem) }
        var showsFiles: Bool { entries.contains { $0.visualItem != nil } }

        var sectionsByDate: [String: [Entry]] {
            Dictionary(grouping: entries, by: \.date)
        }
    }

    var body: some View {
        let dates = isChoosingFiles ? copyItemsByDate : [:]
        Section {
            filePageContent(dates: dates)
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
                .background(
                    AppSurfacePalette.contentBackground,
                    in: .rect(bottomLeadingRadius: 8, bottomTrailingRadius: 8)
                )
                .onDisappear { thumbnailProvider.cancelAll() }
        } header: {
            VStack(alignment: .leading, spacing: 10) {
                if let copySelection {
                    copySelectionToolbar.disabled(!copySelection.isEnabled)
                }
                fileBrowserToolbar(dates: Set(dates.keys))
                if let sourceFilter {
                    ImportPlanOptionRow(
                        L10n.tr("Source"), maximumControlWidth: ImportFormLayout.compactSegmentedControlWidth
                    ) {
                        ImportReviewSegmentedControl(
                            title: L10n.tr("Source"), selection: sourceFilter.selection,
                            options: sourceFilter.options, optionTitle: sourceFilter.title
                        )
                    }
                }
            }
                .id(ScrollTarget.files)
                .padding(14)
                .background(
                    AppSurfacePalette.contentBackground,
                    in: .rect(
                        topLeadingRadius: 8,
                        topTrailingRadius: 8
                    )
                )
                .overlay(alignment: .bottom) { Divider() }
                .zIndex(1)
        }
        .onChange(of: copySelection?.hasExclusions, initial: true) { _, excluded in
            if excluded == true, copyMode == .allNew { copyMode = .files }
        }
        .onChange(of: copyMode) { scrollToFiles() }
    }

    private func datePageEntries(_ dates: [String: [ImportPreviewVisualItem]]) -> [FilePage.Entry] {
        dates.keys.sorted(by: >).flatMap { date -> [FilePage.Entry] in
            if selection.collapsedDates.contains(date) { return [.collapsedDate(date)] }
            return dates[date, default: []].map(FilePage.Entry.file)
        }
    }

    private func filePageContent(dates: [String: [ImportPreviewVisualItem]]) -> some View {
        let entries = isChoosingFiles
            ? datePageEntries(dates)
            : sortedItems(visualItems().filter { $0.rows.contains(where: fileFilter.includes) })
                .map(FilePage.Entry.file)
        let page = FilePage(entries: entries, requestedIndex: selection.page, pageSize: filePageSize)
        return VStack(alignment: .leading, spacing: 8) {
            Group {
                if page.entries.isEmpty {
                    ContentUnavailableView(
                        L10n.tr("No Matching Files"),
                        systemImage: "line.3.horizontal.decrease.circle"
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if previewMode == .list {
                    fileTable(page, dates: dates)
                } else {
                    fileGrid(page, dates: dates)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L10n.tr("Import file preview"))

            if page.pageCount > 1 {
                filePagination(page)
            }
        }
    }

    private var copySelectionToolbar: some View {
        ImportPlanOptionRow(
            L10n.tr("Files to copy"), maximumControlWidth: ImportFormLayout.compactSegmentedControlWidth
        ) {
            ImportReviewSegmentedControl(
                title: L10n.tr("Files to copy"),
                selection: Binding(get: { copyMode }, set: setCopyMode),
                options: ImportCopySelectionMode.allCases, optionTitle: \.title
            )
            .accessibilityIdentifier("import.review.copy-scope")
        }
    }

    private func setCopyMode(_ mode: ImportCopySelectionMode) {
        guard copySelection?.isEnabled == true, mode != copyMode else { return }
        selection.page = 0
        selection.rowID = nil
        focusedFileID = nil
        copyMode = mode
        copySelection?.applyCustomSelection(mode != .allNew)
    }

    private func bulkChoice(_ copySelection: CopySelection) -> some View {
        let choice = copyChoice(for: rows)
        return Button(choice.hasIncludedFiles ? L10n.tr("Clear selection") : L10n.tr("Select all")) {
            copySelection.change(choice.ids, choice.hasIncludedFiles ? .exclude : .include)
        }
        .controlSize(.small)
        .disabled(choice.isEmpty || !copySelection.isEnabled)
        .accessibilityIdentifier("import.review.bulk-copy-selection")
    }

    private var quickLookButton: some View {
        let row = rows.first { $0.id == selection.rowID }
        return Button {
            if let row { showQuickLook(row) }
        } label: {
            HStack(spacing: 5) {
                Label(L10n.tr("Quick Look"), systemImage: "eye")
                Text(L10n.tr("Space"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(row == nil)
        .help(L10n.tr("Press Space for Quick Look"))
        .accessibilityIdentifier("import.review.quick-look")
    }

    private func fileBrowserToolbar(dates: Set<String>) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                fileBrowserHeading
                Spacer(minLength: 8)
                fileBrowserActions(dates: dates)
            }

            VStack(alignment: .leading, spacing: 8) {
                fileBrowserHeading
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { fileBrowserActions(dates: dates) }
                    VStack(alignment: .leading, spacing: 8) { fileBrowserActions(dates: dates) }
                }
            }
        }
    }

    @ViewBuilder
    private func fileBrowserActions(dates: Set<String>) -> some View {
        if !isChoosingFiles { filterMenu }
        if isChoosingFiles, let copySelection {
            dateDisclosureButton(dates: dates)
            bulkChoice(copySelection)
        }
        modePicker
        quickLookButton
        if let showsFileDetails {
            Button {
                showsFileDetails.wrappedValue.toggle()
            } label: {
                Label(L10n.tr("File Details"), systemImage: "sidebar.trailing")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(selection.rowID == nil && !showsFileDetails.wrappedValue)
            .help(L10n.tr("File Details"))
            .accessibilityAddTraits(showsFileDetails.wrappedValue ? .isSelected : [])
            .accessibilityIdentifier("import.review.file-details")
        }
    }

    private func dateDisclosureButton(dates: Set<String>) -> some View {
        let allCollapsed = !dates.isEmpty && dates.isSubset(of: selection.collapsedDates)
        return Button(allCollapsed ? L10n.tr("Expand All") : L10n.tr("Collapse All")) {
            if allCollapsed {
                selection.collapsedDates.subtract(dates)
            } else {
                selection.collapsedDates.formUnion(dates)
            }
            selection.page = 0
            selection.rowID = nil
            focusedFileID = nil
            scrollToFiles()
        }
        .controlSize(.small)
        .disabled(dates.isEmpty)
        .accessibilityIdentifier("import.review.date-disclosure-all")
    }

    private var fileBrowserHeading: some View {
        VStack(alignment: .leading, spacing: 2) {
            if copySelection == nil { Text(L10n.tr("Files")).font(.headline) }
            Text(fileBrowserSubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var fileBrowserSubtitle: String {
        if isChoosingFiles {
            return copyCount == 1 ? L10n.tr("1 file") : L10n.tr("\(copyCount) files")
        }
        let count = L10n.tr("\(fileCount(for: fileFilter)) of \(fileCount(for: .all))")
        return copyCount == 0
            ? L10n.tr("\(count) · Nothing selected")
            : count
    }

    private var filterMenu: some View {
        Picker(L10n.tr("File Filter"), selection: fileFilterBinding) {
            ForEach(ImportPreviewFileFilter.allCases) { filter in
                Text(filterTitle(filter)).tag(filter)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .controlSize(.small)
        .accessibilityIdentifier("import.review.file-filter")
    }

    private var modePicker: some View {
        ImportReviewSegmentedControl(
            title: L10n.tr("Preview mode"),
            selection: $previewMode,
            options: [.list, .grid],
            optionTitle: { $0 == .list ? L10n.tr("List") : L10n.tr("Grid") },
            systemImage: { $0 == .list ? "list.bullet" : "square.grid.2x2" }
        )
        .frame(width: 88)
        .accessibilityIdentifier("import.review.preview-mode")
    }

    private func fileTable(_ page: FilePage, dates: [String: [ImportPreviewVisualItem]]) -> some View {
        ScrollView(.horizontal) {
            fileTableRows(page, dates: dates)
                .containerRelativeFrame(.horizontal, alignment: .leading) { width, _ in
                    // Leave room for the column minimums and the disclosure indentation.
                    page.showsFiles ? max(width, isChoosingFiles ? 730 : 700) : width
                }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .accessibilityIdentifier("import.review.file-table")
    }

    private func fileTableRows(_ page: FilePage, dates: [String: [ImportPreviewVisualItem]]) -> some View {
        LazyVStack(spacing: 0) {
            if page.showsFiles { fileListHeader }
            if isChoosingFiles {
                dateSections(page, dates: dates) { items in
                    ForEach(items, content: tableItem)
                }
            } else {
                ForEach(page.items, content: tableItem)
            }
        }
    }

    @ViewBuilder
    private func tableItem(_ item: ImportPreviewVisualItem) -> some View {
        if item.rows.count == 1 {
            previewListButton(row: item.primaryRow, sidecarDescription: item.sidecarDescription)
        } else {
            HStack(alignment: .top, spacing: 0) {
                if isChoosingFiles, item.usesGroupCopyCheckbox {
                    listCopyChoice(copyChoice(for: item.rows), title: item.title, id: item.primaryRow.id)
                        .padding(.top, 4)
                }
                DisclosureGroup {
                    ForEach(item.rows) { row in
                        previewListButton(row: row, showsCopyChoice: !item.usesGroupCopyCheckbox)
                            .padding(.leading, 8)
                    }
                } label: {
                    ImportPreviewListGroupLabel(
                        item: item,
                        destinationText: destinationText(for: item.primaryRow)
                    )
                    .contextMenu {
                        ReimportSelectionActions(rows: item.rows, setReimportSelection: reimportAction(item.primaryRow))
                    }
                }
                .disclosureGroupStyle(FullWidthDisclosureGroupStyle())
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 2)
        }
    }

    private func dateSections<Content: View>(
        _ page: FilePage, dates: [String: [ImportPreviewVisualItem]],
        @ViewBuilder content: @escaping ([ImportPreviewVisualItem]) -> Content
    ) -> some View {
        let sections = page.sectionsByDate
        return ForEach(sections.keys.sorted(by: >), id: \.self) { date in
            let choice = copyChoice(for: dates[date, default: []].flatMap(\.rows))
            let items = sections[date, default: []].compactMap(\.visualItem)
            ImportCopyDateHeader(
                date: date,
                choice: choice,
                isCollapsed: selection.collapsedDates.contains(date),
                isSelectionEnabled: copySelection?.isEnabled == true,
                toggleCopy: { copySelection?.change(choice.ids, .toggle) },
                toggleDisclosure: { toggleDateDisclosure(date, dates: dates, pageIndex: page.index) }
            )
            if !items.isEmpty { content(items) }
        }
    }

    private func toggleDateDisclosure(_ date: String, dates: [String: [ImportPreviewVisualItem]], pageIndex: Int) {
        if selection.collapsedDates.remove(date) != nil {
            // Use the visible page after filters have reduced the page count.
            selection.page = pageIndex
            if let selectedID = selection.rowID {
                let page = FilePage(entries: datePageEntries(dates), requestedIndex: pageIndex, pageSize: filePageSize)
                if !page.items.contains(where: { $0.rows.contains { $0.id == selectedID } }) {
                    selection.rowID = nil
                    focusedFileID = nil
                }
            }
            return
        }
        selection.collapsedDates.insert(date)
        let entriesBefore = dates.keys.sorted(by: >).prefix { $0 != date }.reduce(0) { count, earlier in
            count + (selection.collapsedDates.contains(earlier) ? 1 : dates[earlier, default: []].count)
        }
        let newPage = min(pageIndex, entriesBefore / filePageSize)
        let selectedDateIsHidden = dates[date, default: []].contains { item in
            item.rows.contains { $0.id == selection.rowID }
        }
        if selectedDateIsHidden || newPage != pageIndex {
            selection.rowID = nil
            focusedFileID = nil
        }
        selection.page = newPage
        if newPage != pageIndex { scrollToFiles() }
    }

    private var fileListHeader: some View {
        HStack(spacing: 12) {
            if isChoosingFiles { Color.clear.frame(width: 18, height: 1) }
            Text(L10n.tr("Status"))
                .frame(width: 112, alignment: .leading)
            Text(L10n.tr("File"))
                .frame(minWidth: 150, maxWidth: 240, alignment: .leading)
            Text(L10n.tr("Kind"))
                .frame(width: 72, alignment: .leading)
            Text(L10n.tr("Size"))
                .frame(width: 80, alignment: .trailing)
            Text(L10n.tr("Destination"))
                .frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.secondary.opacity(0.06))
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func fileGrid(_ page: FilePage, dates: [String: [ImportPreviewVisualItem]]) -> some View {
        if isChoosingFiles {
            LazyVStack(alignment: .leading, spacing: 8) {
                dateSections(page, dates: dates) { items in
                    grid(items)
                }
            }
        } else {
            grid(page.items)
        }
    }

    private func grid(_ items: [ImportPreviewVisualItem]) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 155, maximum: 240), spacing: 10)],
            alignment: .leading,
            spacing: 10
        ) {
            ForEach(items) { item in
                previewButton(for: item.primaryRow) {
                    ImportPreviewGridCell(
                        item: item,
                        isSelected: item.rows.contains { $0.id == selection.rowID },
                        thumbnailProvider: thumbnailProvider
                    )
                }
                .contextMenu {
                    ReimportSelectionActions(rows: item.rows, setReimportSelection: reimportAction(item.primaryRow))
                }
                .accessibilityIdentifier("import.review.grid-item.\(item.primaryRow.id)")
                .overlay(alignment: .topLeading) {
                    let choice = copyChoice(for: item.rows)
                    if isChoosingFiles, !choice.isEmpty {
                        fileCopyCheckbox(choice, title: item.title, id: item.primaryRow.id)
                            .padding(4)
                            .background(.regularMaterial, in: .rect(cornerRadius: 5))
                            .padding(5)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func filePagination(_ page: FilePage) -> some View {
        HStack(spacing: 10) {
            Text(filePageRangeText(page))
                .foregroundStyle(.secondary)

            Spacer(minLength: 8)

            Button {
                selection.page = max(0, page.index - 1)
                selection.rowID = nil
            } label: {
                Label(L10n.tr("Previous Page"), systemImage: "chevron.left")
            }
            .labelStyle(.iconOnly)
            .disabled(page.index == 0)
            .help(L10n.tr("Previous page"))

            Text(L10n.tr("Page \(page.index + 1) of \(page.pageCount)"))
                .monospacedDigit()

            Button {
                selection.page = min(page.pageCount - 1, page.index + 1)
                selection.rowID = nil
            } label: {
                Label(L10n.tr("Next Page"), systemImage: "chevron.right")
            }
            .labelStyle(.iconOnly)
            .disabled(page.index == page.pageCount - 1)
            .help(L10n.tr("Next page"))
        }
        .font(.caption)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.tr("File pages"))
    }

    private func filePageRangeText(_ page: FilePage) -> String {
        let start = page.index * filePageSize + 1
        let end = start + page.entries.count - 1
        return L10n.tr("Showing \(start)\u{2013}\(end) of \(page.itemCount)")
    }

    private var fileFilterBinding: Binding<ImportPreviewFileFilter> {
        Binding {
            fileFilter
        } set: { filter in
            selection.selectFilter(filter)
        }
    }

    private func filterTitle(_ filter: ImportPreviewFileFilter) -> String {
        "\(filter.title) \(fileCount(for: filter))"
    }

    private func fileCount(for filter: ImportPreviewFileFilter) -> Int {
        Set(rows.lazy.filter(filter.includes).map(\.copyUnitKey)).count
    }

    private func sortedItems(_ items: [ImportPreviewVisualItem]) -> [ImportPreviewVisualItem] {
        items.enumerated()
            .sorted { lhs, rhs in
                let leftPriority = lhs.element.rows.map(\.disposition.attention.rawValue).max() ?? 0
                let rightPriority = rhs.element.rows.map(\.disposition.attention.rawValue).max() ?? 0
                if leftPriority != rightPriority {
                    return leftPriority > rightPriority
                }
                let leftWillCopy = lhs.element.rows.contains(where: \.willCopy)
                let rightWillCopy = rhs.element.rows.contains(where: \.willCopy)
                if leftWillCopy != rightWillCopy {
                    return leftWillCopy
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    @ViewBuilder
    private func previewListButton(
        row: ImportPreviewRow, showsCopyChoice: Bool = true, sidecarDescription: String? = nil
    ) -> some View {
        if isChoosingFiles, showsCopyChoice {
            HStack(spacing: 0) {
                listCopyChoice(copyChoice(for: [row]), title: row.filename, id: row.id)
                listPreviewButton(row: row, sidecarDescription: sidecarDescription)
            }
            .padding(.leading, 10)
        } else {
            listPreviewButton(row: row, sidecarDescription: sidecarDescription)
        }
    }

    @ViewBuilder
    private func listCopyChoice(_ choice: ImportCopyChoice, title: String, id: Int64) -> some View {
        if choice.isEmpty {
            Color.clear.frame(width: 18, height: 1)
        } else {
            fileCopyCheckbox(choice, title: title, id: id)
        }
    }

    private func fileCopyCheckbox(_ choice: ImportCopyChoice, title: String, id: Int64) -> some View {
        ImportCopyChoiceToggle(choice: choice, title: L10n.tr("Copy \(title)")) {
            copySelection?.change(choice.ids, .toggle)
        }
        .disabled(copySelection?.isEnabled != true)
        .accessibilityIdentifier("import.review.choose-file.\(id)")
    }

    private func listPreviewButton(row: ImportPreviewRow, sidecarDescription: String?) -> some View {
        let fileContext = [sourceNames[row.id], sidecarDescription].compactMap { $0 }.joined(separator: " · ")
        return previewButton(for: row) {
            ImportPreviewListRow(
                row: row,
                destinationText: destinationText(for: row),
                isSelected: selection.rowID == row.id,
                fileContext: fileContext
            )
        }
        .contextMenu {
            Button(L10n.tr("Quick Look")) {
                selection.rowID = row.id
                showQuickLook(row)
            }
            ReimportSelectionActions(rows: [row], setReimportSelection: reimportAction(row))
        }
    }

    private func previewButton<Label: View>(
        for row: ImportPreviewRow, @ViewBuilder label: () -> Label
    ) -> some View {
        Button {
            selection.rowID = row.id
            focusedFileID = row.id
        } label: {
            label()
                .contentShape(Rectangle())
                .overlay {
                    if focusedFileID == row.id {
                        RoundedRectangle(cornerRadius: previewMode == .grid ? 9 : 3)
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                }
        }
        .buttonStyle(.plain)
        .focusable()
        .focusEffectDisabled()
        .focused($focusedFileID, equals: row.id)
        .onKeyPress(.space, phases: .down) { press in
            guard press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else {
                return .ignored
            }
            selection.rowID = row.id
            showQuickLook(row)
            return .handled
        }
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            selection.rowID = row.id
            showQuickLook(row)
        })
        .accessibilityHint(L10n.tr("Press Space for Quick Look"))
    }

    private func destinationText(for row: ImportPreviewRow) -> String {
        if case .rename(let originalPath, let destinationPath, _) = row.disposition {
            return "\(URL(fileURLWithPath: originalPath).lastPathComponent) → \(URL(fileURLWithPath: destinationPath).lastPathComponent)"
        }
        return row.destinationPath ?? row.status
    }

    private struct GroupKey: Hashable {
        let source: String?
        let group: String
    }

    private func groupKey(for row: ImportPreviewRow) -> GroupKey? {
        row.visualGroupID.map { GroupKey(source: sourceNames[row.id], group: $0) }
    }

    private func visualItems(splitSidecars: Bool = false) -> [ImportPreviewVisualItem] {
        let pairs = rows.compactMap { row in groupKey(for: row).map { ($0, row) } }
        var groups = Dictionary(grouping: pairs, by: \.0).mapValues { $0.map(\.1) }
        var items: [ImportPreviewVisualItem] = []
        for row in rows {
            let sourceName = sourceNames[row.id]
            if let key = groupKey(for: row) {
                guard let members = groups.removeValue(forKey: key) else { continue }
                if splitSidecars && row.visualGroupKind == .videoSidecars {
                    let videoName = members.first { $0.mediaKind == .video }?.filename
                    items.append(contentsOf: members.map { member in
                        ImportPreviewVisualItem(
                            id: "file:\(member.id)", rows: [member], totalGroupCount: 1, sourceName: sourceNames[member.id],
                            associatedVideoName: member.mediaKind == .video ? nil : videoName
                        )
                    })
                } else {
                    items.append(ImportPreviewVisualItem(
                        id: "group:\(row.id)", rows: members, totalGroupCount: members.count, sourceName: sourceName
                    ))
                }
            } else {
                items.append(ImportPreviewVisualItem(
                    id: "file:\(row.id)", rows: [row], totalGroupCount: 1, sourceName: sourceName
                ))
            }
        }
        return items
    }
}

private enum ImportPreviewMode: String {
    case list
    case grid
}

enum ImportPreviewFileFilter: String, CaseIterable, Identifiable {
    case all
    case copy
    case skipped
    case attention

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            return L10n.tr("All")
        case .copy:
            return L10n.tr("Copy")
        case .skipped:
            return L10n.tr("Skipped")
        case .attention:
            return L10n.tr("Attention")
        }
    }

    func includes(_ row: ImportPreviewRow) -> Bool {
        switch self {
        case .all:
            return true
        case .copy:
            return row.willCopy
        case .skipped:
            return !row.willCopy
        case .attention:
            return row.disposition.attention >= .attention
        }
    }
}

private struct PreviewStatusBadge: View {
    @Environment(\.locale) private var locale
    let row: ImportPreviewRow

    var body: some View {
        Label(row.status, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(color)
            .lineLimit(1)
            .accessibilityLabel(L10n.tr("Status, \(row.status)"))
    }

    private var systemImage: String {
        switch row.disposition.attention {
        case .blocking:
            return "exclamationmark.triangle.fill"
        case .attention:
            return "exclamationmark.circle"
        case .informational:
            return "minus.circle"
        case .normal:
            return row.willCopy ? "arrow.down.circle" : "checkmark.circle"
        }
    }

    private var color: Color {
        switch row.disposition.attention {
        case .blocking:
            return .red
        case .attention:
            return .orange
        case .informational:
            return .secondary
        case .normal:
            return row.willCopy ? .green : .secondary
        }
    }
}

private struct ImportPreviewListGroupLabel: View {
    let item: ImportPreviewVisualItem
    let destinationText: String

    var body: some View {
        HStack(spacing: 12) {
            Label(item.status, systemImage: "rectangle.stack")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 112, alignment: .leading)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.rows.first?.visualGroupKind == .insta360Clip ? "Insta360" : item.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(item.subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(minWidth: 150, maxWidth: 240, alignment: .leading)

            Text(item.primaryRow.mediaKind.displayTitle)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)

            Text(L10n.fileSize(item.rows.reduce(Int64(0)) { $0 + $1.size }))
                .foregroundStyle(.secondary)
                .frame(width: 80, alignment: .trailing)

            Text(destinationText)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
                .frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption)
    }
}

private struct ImportPreviewListRow: View {
    @Environment(\.locale) private var locale
    let row: ImportPreviewRow
    let destinationText: String
    let isSelected: Bool
    let fileContext: String

    var body: some View {
        HStack(spacing: 12) {
            PreviewStatusBadge(row: row)
                .frame(width: 112, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.filename)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !fileContext.isEmpty {
                    Text(fileContext)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(minWidth: 150, maxWidth: 240, alignment: .leading)

            Text(row.mediaKind.displayTitle)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)

            Text(L10n.fileSize(row.size))
                .foregroundStyle(.secondary)
                .frame(width: 80, alignment: .trailing)

            Text(destinationText)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(row.willCopy ? .primary : .secondary)
                .frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
                .help(row.destinationPath ?? row.sourcePath)
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AppSurfacePalette.separator.opacity(0.55))
                .frame(height: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        let size = L10n.fileSize(row.size)
        let details = "\(row.filename), \(row.status), \(row.mediaKind.displayTitle), \(size), \(destinationText)"
        return fileContext.isEmpty ? details : "\(fileContext), \(details)"
    }
}

private struct ImportPreviewVisualItem: Identifiable {
    let id: String
    let rows: [ImportPreviewRow]
    let totalGroupCount: Int
    let sourceName: String?
    let associatedVideoName: String?
    let primaryRow: ImportPreviewRow
    var reviewDate: String { primaryRow.photoPairDate ?? primaryRow.date }

    init(
        id: String, rows: [ImportPreviewRow], totalGroupCount: Int, sourceName: String?,
        associatedVideoName: String? = nil
    ) {
        self.id = id
        self.rows = rows
        self.totalGroupCount = totalGroupCount
        self.sourceName = sourceName
        self.associatedVideoName = associatedVideoName
        self.primaryRow = Self.findPrimaryRow(in: rows)
    }

    var sidecarDescription: String? {
        associatedVideoName.map { "\(L10n.tr("Support file")) · \($0)" }
    }

    var isPhotoPair: Bool { rows.first?.visualGroupKind == .rawJPEG }
    var usesGroupCopyCheckbox: Bool { rows.first?.copySelectionGroupKey != nil }

    private static func findPrimaryRow(in rows: [ImportPreviewRow]) -> ImportPreviewRow {
        guard rows.count > 1 else { return rows[0] }
        if rows[0].visualGroupKind == .rawJPEG {
            return rows.first(where: { ["jpg", "jpeg"].contains(URL(fileURLWithPath: $0.filename).pathExtension.lowercased()) })
                ?? rows[0]
        }
        if rows.first?.visualGroupKind == .videoSidecars
            || rows.first?.visualGroupKind == .insta360Clip {
            return rows.first(where: {
                URL(fileURLWithPath: $0.filename).pathExtension.lowercased() == "insv"
            }) ?? rows.first(where: { $0.mediaKind == .video }) ?? rows[0]
        }
        return rows[0]
    }

    var title: String {
        if isPhotoPair {
            return URL(fileURLWithPath: primaryRow.filename).deletingPathExtension().lastPathComponent
        }
        return primaryRow.filename
    }

    var subtitle: String {
        [sourceName, groupDescription].compactMap { $0 }.joined(separator: " · ")
    }

    private var groupDescription: String {
        switch rows.first?.visualGroupKind {
        case .rawJPEG:
            return rows.count == totalGroupCount
                ? L10n.tr("RAW + JPEG · \(rows.count) files")
                : L10n.tr("\(primaryRow.mediaKind.displayTitle) · \(rows.count) of \(totalGroupCount) paired files")
        case .videoSidecars:
            if totalGroupCount == 1 {
                return sidecarDescription ?? primaryRow.mediaKind.displayTitle
            }
            if rows.count == totalGroupCount {
                return L10n.tr("Video + \(max(0, rows.count - 1)) sidecars")
            }
            return L10n.tr("\(primaryRow.mediaKind.displayTitle) · \(rows.count) of \(totalGroupCount) grouped files")
        case .insta360Clip:
            return L10n.tr("\(primaryRow.mediaKind.displayTitle) · \(rows.count) of \(totalGroupCount) grouped files")
        case nil:
            return primaryRow.mediaKind.displayTitle
        }
    }

    var status: String {
        let copyCount = rows.filter(\.willCopy).count
        return ImportPreviewGroupDispositionSummary(
            copyCount: copyCount,
            skippedCount: rows.count - copyCount
        ).mixedStatusTitle ?? primaryRow.status
    }
}

private struct ImportPreviewGridCell: View {
    @Environment(\.locale) private var locale
    let item: ImportPreviewVisualItem
    let isSelected: Bool
    let thumbnailProvider: ImportThumbnailProvider

    @State private var image: NSImage?
    @State private var requestID: UUID?
    @State private var durationText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            thumbnail
            Text(item.title)
                .font(.callout)
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(item.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(8)
        .background(
            isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
            in: RoundedRectangle(cornerRadius: 9)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .onAppear {
            resetThumbnailRequest()
        }
        .onChange(of: item.primaryRow.sourcePath) {
            resetThumbnailRequest()
        }
        .onDisappear {
            thumbnailProvider.cancel(requestID)
            requestID = nil
        }
        .task(id: item.primaryRow.sourcePath) {
            durationText = nil
            guard item.primaryRow.mediaKind == .video else {
                return
            }
            durationText = await thumbnailProvider.durationText(for: sourceURL)
        }
    }

    private var thumbnail: some View {
        RoundedRectangle(cornerRadius: 7)
            .fill(Color.secondary.opacity(0.10))
            .aspectRatio(4 / 3, contentMode: .fit)
            .overlay {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: placeholderImage)
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                }
            }
            .overlay {
                if item.primaryRow.mediaKind == .video {
                    Image(systemName: "play.circle.fill")
                        .font(.title)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.45))
                }
            }
            .overlay(alignment: .topTrailing) {
                Text(item.status)
                    .font(.caption2)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(6)
            }
            .overlay(alignment: .bottomTrailing) {
                if let durationText {
                    Text(durationText)
                        .font(.caption2)
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    private var sourceURL: URL {
        URL(fileURLWithPath: item.primaryRow.sourcePath, isDirectory: false)
    }

    private var placeholderImage: String {
        switch item.primaryRow.mediaKind {
        case .photo:
            return "photo"
        case .video:
            return "video"
        case .unsupported:
            return "doc"
        }
    }

    private var accessibilityLabel: String {
        "\(item.title), \(item.subtitle), \(item.status)"
    }

    private func startThumbnailRequest() {
        requestID = thumbnailProvider.requestThumbnail(
            for: sourceURL,
            modificationDate: item.primaryRow.modificationDateString,
            size: CGSize(width: 240, height: 180),
            scale: NSScreen.main?.backingScaleFactor ?? 2
        ) { thumbnail in
            image = thumbnail
        }
    }

    private func resetThumbnailRequest() {
        thumbnailProvider.cancel(requestID)
        requestID = nil
        image = nil
        durationText = nil
        startThumbnailRequest()
    }
}

struct ImportFileInspector: View {
    @Environment(\.locale) private var locale
    let row: ImportPreviewRow?
    let quickLookAction: () -> Void
    let setReimportSelection: ((Set<Int64>, Bool) -> Void)?

    var body: some View {
        Group {
            if let row {
                details(for: row)
            } else {
                ContentUnavailableView(
                    L10n.tr("File Details"), systemImage: "sidebar.trailing",
                    description: Text(L10n.tr("Select a file to see its details"))
                )
            }
        }
        .navigationTitle(L10n.tr("File Details"))
    }

    private func details(for row: ImportPreviewRow) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(row.filename)
                    .font(.headline)
                    .textSelection(.enabled)
                PreviewStatusBadge(row: row)
                ReimportSelectionActions(rows: [row], setReimportSelection: setReimportSelection)
                    .buttonStyle(.bordered)

                inspectorField(L10n.tr("Type"), value: row.mediaKind.displayTitle)
                inspectorField(L10n.tr("Capture Date"), value: L10n.storedMessage(row.date))
                inspectorField(
                    L10n.tr("Size"),
                    value: L10n.fileSize(row.size)
                )
                inspectorField(L10n.tr("Source"), value: row.sourcePath)
                inspectorField(L10n.tr("Destination"), value: row.destinationPath ?? L10n.tr("No destination"))

                if case .rename(let originalPath, let destinationPath, let reason) = row.disposition {
                    inspectorField(L10n.tr("Original Name"), value: URL(fileURLWithPath: originalPath).lastPathComponent)
                    inspectorField(L10n.tr("Resolved Name"), value: URL(fileURLWithPath: destinationPath).lastPathComponent)
                    if let reason {
                        inspectorField(L10n.tr("Reason"), value: L10n.storedMessage(reason))
                    }
                }

                Button {
                    quickLookAction()
                } label: {
                    Label(L10n.tr("Quick Look"), systemImage: "eye")
                }
                .buttonStyle(.bordered)
            }
            .padding()
        }
        .accessibilityIdentifier("import.review.file-inspector")
    }

    private func inspectorField(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ReimportSelectionActions: View {
    let rows: [ImportPreviewRow]
    let setReimportSelection: ((Set<Int64>, Bool) -> Void)?

    var body: some View {
        let eligible = rows.filter(\.canReimport)
        let selected = rows.filter(\.canSkipReimport)
        if let setReimportSelection, !eligible.isEmpty {
            Button(L10n.tr("Import Anyway")) {
                setReimportSelection(Set(eligible.map(\.id)), true)
            }
            .accessibilityIdentifier("import.review.reimport-selection")
        }
        if let setReimportSelection, !selected.isEmpty {
            Button(L10n.tr("Skip Again")) {
                setReimportSelection(Set(selected.map(\.id)), false)
            }
        }
    }
}

struct ImportReimportControls: View {
    @Environment(\.locale) private var locale
    let rows: [ImportPreviewRow]
    let setReimportSelection: (Set<Int64>, Bool) -> Void

    var body: some View {
        let eligible = rows.filter(\.canReimport)
        let selected = rows.filter(\.canSkipReimport)
        if !eligible.isEmpty || !selected.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if !eligible.isEmpty {
                    Button(L10n.tr("Include All Previously Imported Files")) {
                        setReimportSelection(Set(eligible.map(\.id)), true)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("import.review.reimport-all")
                }
                if !selected.isEmpty {
                    Button(L10n.tr("Clear Re-import Selection")) {
                        setReimportSelection(Set(selected.map(\.id)), false)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }
}
