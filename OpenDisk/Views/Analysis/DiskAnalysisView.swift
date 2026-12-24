import AppKit
import QuickLook
import QuickLookUI
import StoreKit
import SwiftUI

struct DiskAnalysisView: View {
    let rootPath: String
    let rootName: String
    let navigationRequest: NavigationRequest?
    let onScanFinished: () -> Void

    @Environment(ScanAccess.self) private var scanAccess
    @Environment(\.sidebarFolders) private var sidebarFolders
    @Environment(\.requestReview) private var requestReview
    @State private var pendingReveal: String?
    @State private var analyzer = DiskAnalyzer()
    @State private var collector = Collector()
    @State private var isCollectorTargeted = false
    @State private var currentPath: String
    @State private var history = NavigationHistory()
    @State private var pendingFocus: String?
    @State private var hasInitiallyScanned = false
    @State private var searchText = ""
    @State private var searchPresented = false
    @State private var showsDuplicates = false
    @State private var selectedPaths = Set<String>()
    @State private var selectionAnchor: String?
    @State private var quickLookURL: URL?
    @State private var keyMonitor: Any?
    @State private var navigationMonitor: Any?
    @State private var windowNumber: Int?
    @State private var keyBindings = KeyBindingStore.shared
    @State private var sort = FileListSort()
    @State private var metadataStore = FileMetadataStore()
    @AppStorage(FileListColumnSelection.defaultsKey)
    private var storedColumns = FileListColumnSelection.defaultStoredValue
    private let totalUsedDiskSpace: Int64
    @State private var volumeCapacity: VolumeCapacity?
    @AppStorage(FreeSpaceInfo.defaultsKey) private var showFreeSpace = true
    @AppStorage("inspector_visible") private var showInspector = true
    @AppStorage(ListScale.defaultsKey) private var listScaleLevel = ListScale.defaultLevel
    @State private var isVolumeRoot = false
    @State private var listWidth: CGFloat = 0

    init(
        rootPath: String,
        rootName: String = String(localized: "Computer"),
        totalUsedSpace: Int64 = 0,
        navigationRequest: NavigationRequest? = nil,
        onScanFinished: @escaping () -> Void = {}
    ) {
        self.rootPath = rootPath
        self.rootName = rootName
        self.navigationRequest = navigationRequest
        self.onScanFinished = onScanFinished
        self.totalUsedDiskSpace = totalUsedSpace
        self._currentPath = State(initialValue: rootPath)
    }

    var body: some View {
        HSplitView {
            mainColumn
                .frame(minWidth: 340, idealWidth: 600, maxWidth: .infinity, maxHeight: .infinity)
            if showInspector {
                inspectorPane
                    .frame(minWidth: 280, idealWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minHeight: 480, maxHeight: .infinity)
        .navigationTitle(windowTitle)
        .navigationSubtitle(windowSubtitle)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                ControlGroup {
                    Button("Back", systemImage: "chevron.backward", action: goBack)
                        .keyboardShortcut("[", modifiers: .command)
                        .disabled(parentPath == nil && !showsDuplicates)
                        .help("Go up one level (⌘[ or ⌘↑)")
                    Button("Forward", systemImage: "chevron.forward", action: goForward)
                        .keyboardShortcut("]", modifiers: .command)
                        .disabled(!history.canGoForward)
                        .help("Go back into the folder you just left (⌘])")
                }
                .controlGroupStyle(.navigation)
            }
            ToolbarItem(placement: .primaryAction) {
                Button(
                    "Duplicates",
                    systemImage: showsDuplicates ? "square.fill.on.square.fill" : "square.on.square",
                    action: toggleDuplicates
                )
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!showsDuplicates && !analyzer.canFindDuplicates)
                .help(showsDuplicates ? "Hide Duplicates (⇧⌘D)" : "Find duplicate files in this folder (⇧⌘D)")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise", action: rescanFromTop)
                .keyboardShortcut("r", modifiers: .command)
                .help("Rescan from the top level")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Inspector", systemImage: "sidebar.right") {
                    showInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .help(showInspector ? "Hide Inspector (⌥⌘I)" : "Show Inspector (⌥⌘I)")
            }
        }
        .onAppear {
            collector.knownSize = { [analyzer] path in
                analyzer.isScanning ? nil : analyzer.size(ofPath: path)
            }
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    handleKey(event)
                }
            }
            if navigationMonitor == nil {
                navigationMonitor = NSEvent.addLocalMonitorForEvents(
                    matching: [.otherMouseUp, .swipe, .scrollWheel]
                ) { event in
                    handleNavigationEvent(event)
                }
            }
            guard !hasInitiallyScanned else { return }
            hasInitiallyScanned = true
            Task { await scan(rootPath) }
        }
        .task(id: rootPath) {
            await refreshIsVolumeRoot()
            while !Task.isCancelled {
                await refreshVolumeCapacity()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task(id: analyzer.unavailability) {
            await rescanWhenResponding()
        }
        .onChange(of: analyzer.isScanning) { _, isScanning in
            guard !isScanning else { return }
            Task { await refreshVolumeCapacity() }
            recordSidebarFolderSizes()
            if let pendingReveal { reveal(pendingReveal) }
            if !analyzer.rootItems.isEmpty, !analyzer.needsFullDiskAccess {
                onScanFinished()
                A11y.announce(DurationFormatter.scanDuration(analyzer.scanDuration))
                askForReviewIfDue { $0.recordCompletedScan() }
            }
        }
        .onDisappear {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
            if let navigationMonitor {
                NSEvent.removeMonitor(navigationMonitor)
                self.navigationMonitor = nil
            }
            quickLookURL = nil
            analyzer.cancelCurrentScan()
            scanAccess.endAccess(toPath: rootPath)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if analyzer.needsFullDiskAccess {
                Task { await scan(rootPath) }
            }
        }
        .onChange(of: searchText) {
            if isSearchActive { exitDuplicates() }
            analyzer.updateSearch(query: searchText, scope: .all)
            selectedPaths.removeAll()
            selectionAnchor = nil
        }
        .onChange(of: navigationRequest) { _, request in
            guard let request else { return }
            exitSearch()
            reveal(request.path)
        }
        .onChange(of: analyzer.displayVersion) {
            guard let pendingReveal, analyzer.isScanning else { return }
            reveal(pendingReveal)
        }
        .onChange(of: analyzer.duplicatesPath) { _, path in
            if path == nil { showsDuplicates = false }
        }
        .onChange(of: currentPath) {
            exitDuplicates()
            pendingReveal = nil
            metadataStore.removeAll()
            selectedPaths.removeAll()
            selectionAnchor = nil
            if let focus = pendingFocus {
                pendingFocus = nil
                if !focus.hasPrefix("::") { selectedPaths = [focus] }
                selectionAnchor = focus
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: FileDragSource.filesMovedNotification)) { _ in
            refresh()
        }
        .onChange(of: analyzer.currentPath) { _, newPath in
            guard !newPath.isEmpty, newPath != currentPath else { return }
            history.didNavigate(to: newPath)
            currentPath = newPath
        }
        .background(WindowNumberReader { windowNumber = $0 })
        .environment(collector)
        .environment(metadataStore)
        .background {
            Button("Undo Collect") { collector.undo() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!collector.canUndo || searchPresented)
                .opacity(0)
                .accessibilityHidden(true)
            Button("Make Text Bigger") {
                listScaleLevel = ListScale(level: listScaleLevel + 1).level
            }
                .keyboardShortcut("=", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
            Button("Enclosing Folder", action: goBack)
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(parentPath == nil && !showsDuplicates)
                .opacity(0)
                .accessibilityHidden(true)
            ForEach(KeyAction.allCases) { action in
                if let combo = keyBindings.combo(for: action), let shortcut = combo.systemShortcut {
                    Button(action.title) { performShortcut(action) }
                        .keyboardShortcut(shortcut)
                        .disabled(searchPresented)
                        .opacity(0)
                        .accessibilityHidden(true)
                        .id(combo)
                }
            }
        }
    }

    @ViewBuilder
    private var mainColumn: some View {
        VStack(spacing: 0) {
            if !analyzer.rootItems.isEmpty {
                listPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.width
                    } action: { listWidth = $0 }
                    .searchable(
                        text: $searchText,
                        isPresented: $searchPresented,
                        placement: .toolbar,
                        prompt: "Search"
                    )
                ScanStatusBar(
                    isScanning: analyzer.isScanning,
                    phase: analyzer.scanPhase,
                    stepsCompleted: analyzer.scanStepsCompleted,
                    stepsTotal: analyzer.scanStepsTotal,
                    progressFraction: progressFraction,
                    scannedBytes: analyzer.totalDiskScannedBytes,
                    itemsScanned: analyzer.itemsScanned,
                    scanStartDate: analyzer.scanStartDate,
                    scanDuration: analyzer.scanDuration
                ) {
                    if analyzer.scanHasExclusions {
                        SettingsLink {
                            Label("Some items are excluded", systemImage: "eye.slash")
                                .font(.footnote)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 14)
                        .help("This scan skips the items listed under Excluded from Scans in Settings. Their sizes are not counted.")
                    }
                }
            } else if analyzer.isScanning || analyzer.isCheckingAvailability {
                ProgressView("Preparing scan…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyStateView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var isSearchActive: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var visibleDuplicateGroups: [DuplicateGroup] {
        let collected = collector.pathSet
        return analyzer.duplicateGroups.compactMap { group in
            let remaining = group.files.filter { !collected.contains($0.path) }
            guard remaining.count > 1 else { return nil }
            let visible = DuplicateGroup(id: group.id, logicalSize: group.logicalSize, files: remaining)
            return visible.reclaimableBytes > 0 ? visible : nil
        }
    }

    private var visibleItems: [FolderItem] {
        let collected = collector.pathSet
        if showsDuplicates {
            return visibleDuplicateGroups.flatMap { $0.files.map(DuplicatesView.item(for:)) }
        }
        if isSearchActive {
            return analyzer.searchResults.filter { !collected.contains($0.path) }
        }
        let filtered = analyzer.rootItems.filter { item in
            if item.path == HiddenSpaceInfo.sentinelPath {
                let purgeable = analyzer.collectablePurgeableFiles()
                return !purgeable.allSatisfy { collected.contains($0.path) }
            }
            return !collected.contains(item.path)
        }
        return sortedForDisplay(filtered)
    }

    private func sortedForDisplay(_ items: [FolderItem]) -> [FolderItem] {
        displayedSort.sorted(items, metadata: metadataStore.metadata(for:))
    }

    private var displayedSort: FileListSort {
        sort.resolved(visibleColumns: columnSelection.columns)
    }

    private func selectionFiles(in items: [FolderItem]) -> [CollectedFile] {
        items.filter { selectedPaths.contains($0.path) }.map(CollectedFile.init)
    }

    @ViewBuilder
    private var listPane: some View {
        let items = visibleItems
        let kindWidth = FileColumns.kindWidth(for: items, scale: listScale)
        let columns = FileListLayout.columnsThatFit(
            columnSelection.columns, in: listWidth, scale: listScale, kindWidth: kindWidth
        )
        Group {
            if showsDuplicates {
                VStack(spacing: 0) {
                    pathBar
                    Divider()
                    DuplicatesView(
                        groups: visibleDuplicateGroups,
                        resultsVersion: analyzer.duplicatesVersion,
                        scopePath: analyzer.duplicatesPath ?? currentPath,
                        scopeName: windowTitle,
                        isRunning: analyzer.isFindingDuplicates,
                        progress: analyzer.duplicateProgress,
                        selectedPaths: selectedPaths,
                        focusedPath: selectionAnchor,
                        columns: columns,
                        kindWidth: kindWidth,
                        selectionFiles: selectionFiles(in: items),
                        onQuickLook: quickLook,
                        onSelect: selectRow,
                        onOpen: openRow,
                        onKeepOnly: keepOnly,
                        onCancel: exitDuplicates
                    )
                }
            } else if isSearchActive {
                VStack(spacing: 0) {
                    pathBar
                    Divider()
                    SearchResultsView(
                        items: items,
                        resultsVersion: analyzer.searchResultsVersion,
                        totalMatches: analyzer.searchTotalMatches,
                        isRunning: analyzer.isSearchRunning,
                        resultsArePartial: analyzer.searchResultsArePartial,
                        query: searchText,
                        selectedPaths: selectedPaths,
                        focusedPath: selectionAnchor,
                        columns: columns,
                        kindWidth: kindWidth,
                        selectionFiles: selectionFiles(in: items),
                        onQuickLook: quickLook,
                        onSelect: selectRow,
                        onOpen: openRow
                    )
                }
            } else {
                ScanResultsView(
                    items: items,
                    displayVersion: analyzer.displayVersion,
                    selectedPaths: selectedPaths,
                    focusedPath: selectionAnchor,
                    columns: columns,
                    kindWidth: kindWidth,
                    selectionFiles: selectionFiles(in: items),
                    onQuickLook: quickLook,
                    onSelect: selectRow,
                    onOpen: openRow
                ) {
                    VStack(spacing: 0) {
                        pathBar
                        columnHeader(columns: columns, kindWidth: kindWidth)
                    }
                }
                .id(currentPath)
            }
        }
        .environment(\.listScale, listScale)
        .task(id: MetadataRequest(items: items, columns: columns, version: listVersion)) {
            guard columns.contains(where: \.needsMetadata) else { return }
            await metadataStore.load(
                items.map(\.path),
                includingLastOpenedDate: columns.contains(.lastOpened)
            )
        }
        .quickLookPreview(
            $quickLookURL,
            in: items.compactMap {
                $0.path.hasPrefix("::") ? nil : URL(fileURLWithPath: $0.path)
            }
        )
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard !event.isARepeat || isRepeatable(event) else { return event }
        if event.window?.firstResponder is NSTextView { return event }
        let inPreviewPanel = event.window is QLPreviewPanel
        if inPreviewPanel, !keyMatchesQuickLook(event) { return event }
        guard let match = keyBindings.match(event, includingSystemHandled: inPreviewPanel) else {
            return event
        }
        perform(match)
        return nil
    }

    private func performShortcut(_ action: KeyAction) {
        let isRepeat = NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.isARepeat == true
        guard !isRepeat || action == .moveDown || action == .moveUp else { return }
        perform(KeyBindingStore.Match(action: action, extendsSelection: false))
    }

    private func isRepeatable(_ event: NSEvent) -> Bool {
        guard let match = keyBindings.match(event) else { return false }
        return match.action == .moveDown || match.action == .moveUp
    }

    private func keyMatchesQuickLook(_ event: NSEvent) -> Bool {
        keyBindings.match(event)?.action == .quickLook
    }

    private func perform(_ match: KeyBindingStore.Match) {
        switch match.action {
        case .moveDown:
            moveFocus(by: 1, extending: match.extendsSelection)
        case .moveUp:
            moveFocus(by: -1, extending: match.extendsSelection)
        case .openSelected:
            openFocusedItem()
        case .enclosingFolder:
            goBack()
        case .addToCollector:
            collectSelection()
        case .quickLook:
            toggleQuickLook()
        case .showInFinder:
            showSelectionInFinder()
        case .selectAll:
            selectAllItems()
        }
    }

    private var focusedItem: FolderItem? {
        let items = visibleItems
        if let anchor = selectionAnchor, let item = items.first(where: { $0.path == anchor }) {
            return item
        }
        return items.first { selectedPaths.contains($0.path) }
    }

    private func moveFocus(by offset: Int, extending: Bool) {
        let items = visibleItems
        guard !items.isEmpty else { return }
        let currentIndex = focusedItem.flatMap { item in items.firstIndex { $0.path == item.path } }
        let nextIndex: Int
        if let currentIndex {
            nextIndex = min(max(currentIndex + offset, 0), items.count - 1)
        } else {
            nextIndex = offset > 0 ? 0 : items.count - 1
        }
        let next = items[nextIndex]
        let selectable = !next.path.hasPrefix("::")
        if extending, selectable {
            selectedPaths.insert(next.path)
            if let current = focusedItem, !current.path.hasPrefix("::") {
                selectedPaths.insert(current.path)
            }
        } else {
            selectedPaths = selectable ? [next.path] : []
        }
        selectionAnchor = next.path
        if quickLookURL != nil, selectable {
            quickLookURL = URL(fileURLWithPath: next.path)
        }
    }

    private func openFocusedItem() {
        guard let item = focusedItem else { return }
        if isSearchActive {
            openSearchResult(item)
        } else if item.isDirectory {
            navigateToFolder(item)
        } else {
            quickLook(item)
        }
    }

    private func collectSelection() {
        let items = visibleItems
        var files = items.filter { selectedPaths.contains($0.path) }.map(CollectedFile.init)
        if files.isEmpty, let item = focusedItem {
            files = [CollectedFile(item)]
        }
        guard !files.isEmpty else { return }
        let nextAnchor = nextFocus(after: files.map(\.path), in: items)
        guard collect(files) else { return }
        selectionAnchor = nextAnchor
        if let nextAnchor, !nextAnchor.hasPrefix("::") {
            selectedPaths = [nextAnchor]
        }
    }

    private func nextFocus(after removed: [String], in items: [FolderItem]) -> String? {
        let removedSet = Set(removed)
        guard let lastIndex = items.lastIndex(where: { removedSet.contains($0.path) }) else {
            return nil
        }
        if let after = items[lastIndex...].first(where: { !removedSet.contains($0.path) }) {
            return after.path
        }
        return items[..<lastIndex].last { !removedSet.contains($0.path) }?.path
    }

    private func toggleQuickLook() {
        if quickLookURL != nil {
            quickLookURL = nil
            return
        }
        guard let target = quickLookTarget else { return }
        quickLookURL = target
        centerQuickLookPanel()
    }

    private func showSelectionInFinder() {
        var paths = visibleItems.filter { selectedPaths.contains($0.path) }.map(\.path)
        if paths.isEmpty, let item = focusedItem, !item.path.hasPrefix("::") {
            paths = [item.path]
        }
        guard !paths.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
    }

    private func selectAllItems() {
        selectedPaths = Set(visibleItems.map(\.path).filter { !$0.hasPrefix("::") })
    }

    private func quickLook(_ item: FolderItem) {
        guard !item.path.hasPrefix("::") else { return }
        selectedPaths = [item.path]
        selectionAnchor = item.path
        quickLookURL = URL(fileURLWithPath: item.path)
        centerQuickLookPanel()
    }

    private func centerQuickLookPanel(attempts: Int = 10) {
        guard quickLookURL != nil else { return }
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(), panel.isVisible,
              let window = NSApp.mainWindow else {
            if attempts > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                    centerQuickLookPanel(attempts: attempts - 1)
                }
            }
            return
        }
        var frame = panel.frame
        frame.origin = NSPoint(
            x: window.frame.midX - frame.width / 2,
            y: window.frame.midY - frame.height / 2
        )
        if let screen = (window.screen ?? NSScreen.main)?.visibleFrame {
            frame.origin.x = min(
                max(frame.origin.x, screen.minX),
                max(screen.minX, screen.maxX - frame.width)
            )
            frame.origin.y = min(
                max(frame.origin.y, screen.minY),
                max(screen.minY, screen.maxY - frame.height)
            )
        }
        panel.setFrame(frame, display: true)
    }

    private var quickLookTarget: URL? {
        let items = visibleItems
        if let selected = items.first(where: {
            selectedPaths.contains($0.path) && !$0.path.hasPrefix("::")
        }) {
            return URL(fileURLWithPath: selected.path)
        }
        if let anchor = selectionAnchor, !anchor.hasPrefix("::"),
           items.contains(where: { $0.path == anchor }) {
            return URL(fileURLWithPath: anchor)
        }
        return nil
    }

    private var listScale: ListScale { ListScale(level: listScaleLevel) }

    private var columnSelection: FileListColumnSelection {
        FileListColumnSelection(storedValue: storedColumns)
    }

    private var listVersion: Int {
        if showsDuplicates { return analyzer.duplicatesVersion }
        return isSearchActive ? analyzer.searchResultsVersion : analyzer.displayVersion
    }

    private struct MetadataRequest: Equatable {
        let paths: [String]
        let columns: [FileListColumn]
        let version: Int

        init(items: [FolderItem], columns: [FileListColumn], version: Int) {
            paths = items.map(\.path)
            self.columns = columns
            self.version = version
        }
    }

    private var pathBar: some View {
        BreadcrumbBar(
            currentPath: currentPath,
            rootPath: rootPath,
            rootName: rootName,
            sizeOfPath: analyzer.size(ofPath:),
            onNavigate: { navigateLeavingSearch(to: $0) }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func columnHeader(columns: [FileListColumn], kindWidth: CGFloat) -> some View {
        HStack(spacing: FileColumns.spacing) {
            Color.clear
                .frame(width: listScale.icon, height: 1)
            sortHeaderButton(.name, String(localized: "Name"))
                .frame(maxWidth: .infinity, alignment: .leading)
            sortHeaderButton(.size, String(localized: "Size"))
                .frame(width: listScale.scaled(FileColumns.size), alignment: .trailing)
            Color.clear
                .frame(width: listScale.scaled(FileColumns.bar), height: 1)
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

    private func selectRow(_ item: FolderItem) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        let selectable = !item.path.hasPrefix("::")

        if selectable && modifiers.contains(.shift) {
            let items = visibleItems
            if let anchor = selectionAnchor,
               let anchorIndex = items.firstIndex(where: { $0.path == anchor }),
               let clickedIndex = items.firstIndex(where: { $0.path == item.path }) {
                let range = min(anchorIndex, clickedIndex)...max(anchorIndex, clickedIndex)
                selectedPaths = Set(
                    items[range].map(\.path).filter { !$0.hasPrefix("::") }
                )
            } else {
                selectedPaths = [item.path]
                selectionAnchor = item.path
            }
            return
        }
        if selectable && modifiers.contains(.command) {
            if selectedPaths.contains(item.path) {
                selectedPaths.remove(item.path)
            } else {
                selectedPaths.insert(item.path)
            }
            selectionAnchor = item.path
            return
        }

        selectedPaths = selectable ? [item.path] : []
        selectionAnchor = item.path
    }

    private func openRow(_ item: FolderItem) {
        selectionAnchor = item.path
        if isSearchActive {
            selectedPaths.removeAll()
            openSearchResult(item)
        } else if item.isDirectory {
            selectedPaths.removeAll()
            navigateToFolder(item)
        } else {
            quickLook(item)
        }
    }

    private func openSearchResult(_ item: FolderItem) {
        let destination = item.isDirectory
            ? item.path
            : (item.path as NSString).deletingLastPathComponent
        searchPresented = false
        searchText = ""
        navigateToPath(destination)
    }

    @ViewBuilder
    private var inspectorPane: some View {
        VStack(spacing: 0) {
            Group {
                if let chartRoot = analyzer.chartRoot {
                    RingsChartView(
                        root: chartRoot,
                        freeBytes: chartFreeBytes,
                        onSelectDirectory: { navigateLeavingSearch(to: $0) },
                        onSelectCenter: {
                            exitSearch()
                            goBack()
                        }
                    )
                } else if analyzer.isScanning || !analyzer.rootItems.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(8)
            .padding(.bottom, Self.collectorReservedHeight)
        }
        .overlay(alignment: .bottom) {
            CollectorBar(collector: collector, isTargeted: isCollectorTargeted) { freedBytes in
                askForReviewIfDue { $0.recordCleanup(freedBytes: freedBytes) }
                history.reset()
                currentPath = rootPath
                Task { await scan(rootPath) }
            }
        }
        .coordinateSpace(.collectorDrop)
        .overlay {
            InAppFileDropTarget(
                onTargetChange: { isCollectorTargeted = $0 },
                perform: handleCollectorDrop
            )
        }
    }

    private static let collectorReservedHeight: CGFloat = 64

    private func askForReviewIfDue(_ isDue: (ReviewPrompt) -> Bool) {
        guard ReviewPrompt.isAvailable, isDue(ReviewPrompt()) else { return }
        Task {
            try? await Task.sleep(for: .seconds(2))
            requestReview()
        }
    }

    private var chartFreeBytes: Int64? {
        guard showFreeSpace, isVolumeRoot, currentPath == rootPath,
              let capacity = volumeCapacity, capacity.available > 0
        else { return nil }
        return capacity.available
    }

    private func handleCollectorDrop(_ files: [CollectedFile], at location: CGPoint) -> Bool {
        if collector.draggingOut != nil {
            collector.resolveDragOut(droppedAt: location)
            return true
        }
        return collect(files)
    }

    @discardableResult
    private func collect(_ files: [CollectedFile]) -> Bool {
        let expanded = files.flatMap { file in
            file.path == HiddenSpaceInfo.sentinelPath
                ? analyzer.collectablePurgeableFiles()
                : [file]
        }
        collector.flagDraggedProtected(nil)
        let allowed = expanded.filter { !ProtectedPaths.isProtected($0.path) }
        guard !allowed.isEmpty else { return false }
        collector.add(allowed)
        selectedPaths.subtract(allowed.map(\.path))
        return true
    }

    private func refresh() {
        metadataStore.removeAll()
        Task {
            await scan(currentPath.hasPrefix("::") ? rootPath : currentPath)
        }
    }

    private func rescanFromTop() {
        metadataStore.removeAll()
        history.reset()
        currentPath = rootPath
        Task { await scan(rootPath) }
    }

    private var progressFraction: Double? {
        guard totalUsedDiskSpace > 0 else { return nil }
        return min(1.0, Double(analyzer.totalDiskScannedBytes) / Double(totalUsedDiskSpace))
    }

    private func refreshVolumeCapacity() async {
        let path = rootPath
        guard let capacity = await VolumeProbe.shared.run(
            "capacity:" + path, timeout: VolumeProbe.timeout,
            { DeviceMonitor.volumeCapacity(ofPath: path) }
        ) else { return }
        if capacity != volumeCapacity { volumeCapacity = capacity }
    }

    private func scan(_ path: String) async {
        await scanAccess.beginAccessWithoutBlocking(toPath: rootPath)
        await analyzer.scanDirectory(path)
    }

    private func rescanWhenResponding() async {
        guard analyzer.unavailability == .notResponding else { return }
        let path = rootPath
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            let availability = await VolumeProbe.shared.availability(ofPath: path)
            guard !Task.isCancelled else { return }
            if availability != .notResponding {
                Task { await scan(path) }
                return
            }
        }
    }

    private func refreshIsVolumeRoot() async {
        let path = rootPath
        let isVolume = await VolumeProbe.shared.run(
            "is-volume:" + path, timeout: VolumeProbe.timeout
        ) {
            (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isVolumeKey]))?.isVolume ?? false
        }
        if let isVolume { isVolumeRoot = isVolume }
    }

    private var windowTitle: String {
        if currentPath == rootPath { return rootName }
        if currentPath.hasPrefix("::") { return String(currentPath.dropFirst(2)) }
        return (currentPath as NSString).lastPathComponent
    }

    private var windowSubtitle: String {
        var parts: [String] = []
        if analyzer.displayedTotalBytes > 0 {
            let count = analyzer.rootItems.count
            parts.append("\(ByteFormatter.formatFileSize(analyzer.displayedTotalBytes)) · " + String(localized: "\(count) items"))
        } else if analyzer.isScanning {
            parts.append(String(localized: "Scanning…"))
        }
        if !analyzer.sessionScanFailures.isEmpty,
           currentPath == rootPath || currentPath == HiddenSpaceInfo.sentinelPath {
            parts.append(String(localized: "AI session scan incomplete"))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if let unavailability = analyzer.unavailability {
            ContentUnavailableView {
                if unavailability == .notResponding {
                    Label("Location Not Responding", systemImage: "externaldrive.badge.exclamationmark")
                } else {
                    Label("Location Not Available", systemImage: "externaldrive.badge.xmark")
                }
            } description: {
                if unavailability == .notResponding {
                    Text("\(rootName) isn't responding. If it's a network volume, make sure the server or device is on and connected, then try again. You can also choose another location in the sidebar.")
                } else {
                    Text("OpenDisk can't open \(rootName). It may have been disconnected or ejected. Reconnect it and try again, or choose another location in the sidebar.")
                }
            } actions: {
                Button("Try Again") {
                    Task { await scan(rootPath) }
                }
                .buttonStyle(.borderedProminent)
            }
        } else if analyzer.needsFullDiskAccess {
            ContentUnavailableView {
                Label("Full Disk Access Required", systemImage: "exclamationmark.shield")
            } description: {
                Text("OpenDisk needs Full Disk Access to analyze your entire system. Turn it on in System Settings, then **quit and reopen OpenDisk**. macOS only applies the change to a freshly launched app.")
            } actions: {
                Button("Open System Settings") {
                    FullDiskAccess.openSystemSettings()
                }
                .buttonStyle(.borderedProminent)
                Button("Quit & Reopen") {
                    FullDiskAccess.relaunch()
                }
            }
        } else if analyzer.unreadableDirectories > 0 {
            ContentUnavailableView {
                Label("Couldn't Read This Location", systemImage: "lock.slash")
            } description: {
                Text("macOS denied access to this location. Check its permissions, or remove and re-grant it, then rescan.")
            } actions: {
                Button("Rescan") {
                    Task { await scan(rootPath) }
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            ContentUnavailableView(
                "Nothing to Show",
                systemImage: "folder",
                description: Text("This folder is empty, or nothing in it was large enough to scan.")
            )
        }
    }

    private func reveal(_ path: String) {
        pendingReveal = nil
        guard path != currentPath else { return }
        if path == rootPath {
            guard showContents(of: rootPath) else { return }
            history.reset()
            currentPath = rootPath
            return
        }
        if analyzer.navigateToPath(path) {
            history.didNavigate(to: path)
            currentPath = path
        } else if analyzer.isScanning {
            pendingReveal = path
            analyzer.prioritize(path)
        } else {
            navigateToPath(path)
        }
    }

    private func recordSidebarFolderSizes() {
        guard !analyzer.rootItems.isEmpty else { return }
        for path in sidebarFolders.paths where SidebarFolders.path(path, isInside: rootPath) {
            if let size = analyzer.size(ofPath: path) {
                FolderSizeStore.shared.record(size, for: path)
            }
        }
    }

    private func navigateToFolder(_ item: FolderItem) {
        guard item.isDirectory else { return }
        navigateToPath(item.path)
    }

    private var parentPath: String? {
        NavigationHistory.parent(of: currentPath, root: rootPath)
    }

    private func goBack() {
        if showsDuplicates {
            exitDuplicates()
            return
        }
        guard let parentPath else { return }
        guard showContents(of: parentPath) else { return }
        history.didGoBack(from: currentPath)
        pendingFocus = NavigationHistory.childLeading(to: currentPath, from: parentPath)
            ?? (currentPath.hasPrefix("::") ? currentPath : nil)
        currentPath = parentPath
    }

    private func goForward() {
        guard let target = history.forwardTarget, target != currentPath else { return }
        guard showContents(of: target) else { return }
        _ = history.goForward()
        currentPath = target
    }

    private func exitSearch() {
        guard isSearchActive || searchPresented else { return }
        searchPresented = false
        searchText = ""
    }

    private func toggleDuplicates() {
        if showsDuplicates {
            exitDuplicates()
            return
        }
        guard analyzer.canFindDuplicates else { return }
        exitSearch()
        selectedPaths.removeAll()
        selectionAnchor = nil
        showsDuplicates = true
        analyzer.findDuplicates(in: currentPath)
    }

    private func exitDuplicates() {
        guard showsDuplicates else { return }
        showsDuplicates = false
        selectedPaths.removeAll()
        selectionAnchor = nil
        analyzer.clearDuplicates()
    }

    private func keepOnly(_ item: FolderItem, in group: DuplicateGroup) {
        let others = group.files
            .filter { $0.path != item.path }
            .map { CollectedFile(DuplicatesView.item(for: $0)) }
        collect(others)
    }

    private func navigateLeavingSearch(to path: String) {
        exitSearch()
        navigateToPath(path)
    }

    private func navigateToPath(_ path: String) {
        guard path != currentPath else { return }
        guard showContents(of: path) else { return }
        history.didNavigate(to: path)
        pendingFocus = NavigationHistory.childLeading(to: currentPath, from: path)
        currentPath = path
    }

    private func handleNavigationEvent(_ event: NSEvent) -> NSEvent? {
        guard event.windowNumber == windowNumber, !isSearchActive else { return event }
        switch event.type {
        case .otherMouseUp:
            switch event.buttonNumber {
            case 3: goBack()
            case 4: goForward()
            default: return event
            }
            return nil
        case .swipe:
            if event.deltaX > 0 {
                goBack()
            } else if event.deltaX < 0 {
                goForward()
            } else {
                return event
            }
            return nil
        case .scrollWheel:
            return trackTwoFingerSwipe(event) ? nil : event
        default:
            return event
        }
    }

    private func trackTwoFingerSwipe(_ event: NSEvent) -> Bool {
        guard NSEvent.isSwipeTrackingFromScrollEventsEnabled,
              event.phase == .began, event.hasPreciseScrollingDeltas,
              abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        else { return false }
        let canGoBack = parentPath != nil
        let canGoForward = history.canGoForward
        if event.scrollingDeltaX > 0 ? !canGoBack : !canGoForward { return false }
        var handled = false
        event.trackSwipeEvent(
            options: [.lockDirection, .clampGestureAmount],
            dampenAmountThresholdMin: canGoForward ? -1 : 0,
            max: canGoBack ? 1 : 0
        ) { amount, phase, isComplete, _ in
            guard phase == .ended, !handled else { return }
            handled = true
            MainActor.assumeIsolated {
                if amount > 0 { goBack() } else if amount < 0 { goForward() }
            }
        }
        return true
    }

    private func showContents(of path: String) -> Bool {
        if analyzer.navigateToPath(path) { return true }
        guard !analyzer.isScanning, !path.hasPrefix("::") else { return false }
        Task { await scan(path) }
        return true
    }
}

private struct WindowNumberReader: NSViewRepresentable {
    let onChange: (Int?) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onChange = onChange
    }

    final class ReaderView: NSView {
        var onChange: ((Int?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let number = window?.windowNumber
            DispatchQueue.main.async { [weak self] in
                self?.onChange?(number)
            }
        }
    }
}

#Preview {
    NavigationSplitView {
        EmptyView()
    } detail: {
        DiskAnalysisView(rootPath: "/", totalUsedSpace: 500_000_000_000)
    }
}

private extension KeyCombo {
    var systemShortcut: KeyboardShortcut? {
        guard let key = systemKey else { return nil }
        var flags: EventModifiers = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return KeyboardShortcut(KeyEquivalent(key), modifiers: flags)
    }
}
