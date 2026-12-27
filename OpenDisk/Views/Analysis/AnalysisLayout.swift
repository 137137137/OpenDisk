import QuickLook
import SwiftUI
import OSLog

struct AnalysisLayout<Header: View>: View {
    let analyzer: DiskAnalyzer
    let collector: Collector
    let metadataStore: FileMetadataStore
    let selection: AnalysisSelection
    let mode: AnalysisListing.Mode
    let searchText: String
    let windowTitle: String
    @Binding var prepared: AnalysisListing
    @Binding var quickLookURL: URL?
    @Binding var sort: FileListSort
    let quickLook: (FolderItem) -> Void
    let selectRow: (FolderItem) -> Void
    let openRow: (FolderItem) -> Void
    let keepOnly: (FolderItem, DuplicateGroup) -> Void
    let exitDuplicates: () -> Void
    @ViewBuilder let pathBar: Header

    @AppStorage(FileListColumnSelection.defaultsKey)
    private var storedColumns = FileListColumnSelection.defaultStoredValue
    @AppStorage(ListScale.defaultsKey) private var listScaleLevel = ListScale.defaultLevel
    @State private var listWidth: CGFloat = 0
    @State private var folderRows = AnalysisListing()
    @State private var selectionFiles = SelectionFilesCache()

    private var currentPath: String { analyzer.currentPath }
    private var listScale: ListScale { ListScale(level: listScaleLevel) }
    private var columnSelection: FileListColumnSelection { FileListColumnSelection(storedValue: storedColumns) }
    private var displayedSort: FileListSort { sort.resolved(visibleColumns: columnSelection.columns) }

    private var request: AnalysisListing.Request {
        let version = mode.version(in: analyzer)
        let sort = mode == .directory ? displayedSort : FileListSort()
        let metadataVersion: Int
        if case .column(let column) = sort.field, column.needsMetadata {
            metadataVersion = metadataStore.version
        } else {
            metadataVersion = 0
        }
        return AnalysisListing.Request(
            path: currentPath, mode: mode, version: version, sort: sort, collected: collector.pathSet,
            metadataVersion: metadataVersion, showsKind: columnSelection.contains(.kind)
        )
    }

    private struct MetadataRequest: Equatable {
        let listing: AnalysisListing.Request?
        let columns: [FileListColumn]
    }

    private func shownListing(for request: AnalysisListing.Request) -> AnalysisListing {
        if prepared.matches(path: currentPath, mode: mode, version: request.version) { return prepared }
        if mode != .duplicates, prepared.request?.mode == mode { return prepared }
        if mode == .directory, folderRows.matches(path: currentPath, mode: mode, version: request.version) {
            return folderRows
        }
        return AnalysisListing()
    }

    var body: some View {
        let request = request
        let listing = shownListing(for: request)
        let items = listing.items
        let selectionFiles = selectionFiles.files(for: selection, in: listing)
        let kindWidth = FileColumns.kindWidth(for: listing.kindLabels, scale: listScale)
        let columns = FileListLayout.columnsThatFit(
            columnSelection.columns, in: listWidth, scale: listScale, kindWidth: kindWidth
        )
        Group {
            if mode == .duplicates {
                VStack(spacing: 0) {
                    pathBar
                    Divider()
                    DuplicatesView(
                        groups: listing.groups,
                        resultsVersion: listing.request?.version ?? -1,
                        scopePath: analyzer.duplicates.path ?? currentPath,
                        scopeName: windowTitle,
                        isRunning: analyzer.duplicates.isRunning || listing.request?.version != request.version,
                        progress: analyzer.duplicates.progress,
                        selectedPaths: selection.paths,
                        focusedPath: selection.anchor,
                        columns: columns,
                        kindWidth: kindWidth,
                        selectionFiles: selectionFiles,
                        onQuickLook: quickLook,
                        onSelect: selectRow,
                        onOpen: openRow,
                        onKeepOnly: keepOnly,
                        onCancel: exitDuplicates
                    )
                }
            } else if mode == .search {
                VStack(spacing: 0) {
                    pathBar
                    Divider()
                    SearchResultsView(
                        items: items,
                        resultsVersion: listing.request?.version ?? -1,
                        totalMatches: analyzer.search.results.totalMatches,
                        isRunning: analyzer.search.isRunning || listing.request?.version != request.version,
                        resultsArePartial: analyzer.search.resultsArePartial,
                        query: searchText,
                        selectedPaths: selection.paths,
                        focusedPath: selection.anchor,
                        columns: columns,
                        kindWidth: kindWidth,
                        selectionFiles: selectionFiles,
                        onQuickLook: quickLook,
                        onSelect: selectRow,
                        onOpen: openRow
                    )
                }
            } else {
                ScanResultsView(
                    items: items,
                    displayVersion: listing.request?.version ?? -1,
                    maxSize: listing.maximumSize,
                    indices: listing.indices,
                    selectedPaths: selection.paths,
                    focusedPath: selection.anchor,
                    columns: columns,
                    kindWidth: kindWidth,
                    selectionFiles: selectionFiles,
                    onQuickLook: quickLook,
                    onSelect: selectRow,
                    onOpen: openRow
                ) {
                    VStack(spacing: 0) {
                        pathBar
                        columnHeader(columns: columns, kindWidth: kindWidth)
                    }
                }
                .id(listing.request?.path ?? currentPath)
            }
        }
        .environment(\.listScale, listScale)
        .environment(\.showsSizeBar, FileListLayout.showsSizeBar(in: listWidth, scale: listScale))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
        .task(id: request) {
            guard prepared.request != request else { return }
            let source = mode == .search ? analyzer.search.results.items : analyzer.rootItems
            let showsEarlierRows = prepared.request?.mode == mode
            if mode == .directory, analyzer.isPreparingDirectory, showsEarlierRows { return }
            if mode == .search, analyzer.search.isRunning, source.isEmpty, showsEarlierRows { return }
            let groups = analyzer.duplicates.groups
            let caches = analyzer.cacheEntries
            let metadata = metadataStore.metadataByPath
            do {
                let next = try await inBackground {
                    try AnalysisListing.prepare(
                        request: request, items: source, groups: groups, caches: caches, metadata: metadata
                    )
                }
                guard !Task.isCancelled, request == self.request else { return }
                prepared = next
                if mode == .directory { folderRows = next }
            } catch is CancellationError {
                return
            } catch {
                Diagnostics.scanning.error("List preparation failed, code \((error as NSError).code)")
            }
        }
        .task(id: MetadataRequest(listing: listing.request, columns: columns)) {
            guard columns.contains(where: \.needsMetadata) else { return }
            let sortsByMetadata: Bool
            if case .column(let column) = displayedSort.field { sortsByMetadata = column.needsMetadata } else { sortsByMetadata = false }
            await metadataStore.load(
                items, includingLastOpenedDate: columns.contains(.lastOpened),
                publishingProgressively: !sortsByMetadata || mode != .directory
            )
        }
        .quickLookPreview($quickLookURL, in: listing.urls)
    }

    private func columnHeader(columns: [FileListColumn], kindWidth: CGFloat) -> some View {
        HStack(spacing: FileColumns.spacing) {
            Color.clear
                .frame(width: listScale.icon, height: 1)
            sortHeaderButton(.name, String(localized: "Name"))
                .frame(maxWidth: .infinity, alignment: .leading)
            sortHeaderButton(.size, String(localized: "Size"))
                .frame(width: listScale.scaled(FileColumns.size), alignment: .trailing)
            if FileListLayout.showsSizeBar(in: listWidth, scale: listScale) {
                Color.clear
                    .frame(width: listScale.scaled(FileColumns.bar), height: 1)
            }
            ForEach(columns) { column in
                columnTitle(column)
                    .frame(width: column.width(scale: listScale, kindWidth: kindWidth), alignment: .leading)
            }
        }
        .font(.system(size: listScale.headerFontSize, weight: .medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, FileColumns.inset * 2)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .contextMenu { FileListColumnToggles() }
    }

    @ViewBuilder
    private func columnTitle(_ column: FileListColumn) -> some View {
        if column.isSortable {
            sortHeaderButton(.column(column), column.title)
        } else {
            Text(column.title)
        }
    }

    private func sortHeaderButton(_ field: FileListSortField, _ label: String) -> some View {
        let isSorted = displayedSort.field == field
        return Button {
            sort = displayedSort
            sort.select(field)
        } label: {
            HStack(spacing: 3) {
                Text(label)
                Image(systemName: displayedSort.ascending ? "chevron.up" : "chevron.down")
                    .font(.system(size: max(8, listScale.headerFontSize - 3), weight: .bold))
                    .opacity(isSorted ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityValue(isSorted ? Text(displayedSort.ascending ? "Sorted ascending" : "Sorted descending") : Text(verbatim: ""))
        .accessibilityAddTraits(isSorted ? .isSelected : [])
    }
}
