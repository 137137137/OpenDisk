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
    @State private var analyzer: DiskAnalyzer
    @State private var collector: Collector
    @State private var drag = CollectorDrag()
    private var currentPath: String { analyzer.currentPath }
    @State private var history = NavigationHistory()
    @State private var pendingFocus: String?
    @State private var hasInitiallyScanned = false
    @State private var searchText = ""
    @State private var searchPresented = false
    @State private var selection = AnalysisSelection()
    @State private var prepared = AnalysisListing()
    @State private var quickLookURL: URL?
    @State private var sort = FileListSort()
    @State private var metadataStore = FileMetadataStore()
    private let totalUsedDiskSpace: Int64
    @AppStorage("inspector_visible") private var showInspector = true
    @AppStorage(ListScale.defaultsKey) private var listScaleLevel = ListScale.defaultLevel
    private var showsDuplicates: Bool { analyzer.duplicates.path != nil }
    private var mode: AnalysisListing.Mode { showsDuplicates ? .duplicates : (isSearchActive ? .search : .directory) }
    private var listing: AnalysisListing {
        guard !analyzer.rootItems.isEmpty,
              prepared.matches(path: currentPath, mode: mode, version: mode.version(in: analyzer)) else {
            return AnalysisListing()
        }
        return prepared
    }

    init(
        rootPath: String,
        rootName: String = String(localized: "Computer"),
        totalUsedSpace: Int64 = 0,
        navigationRequest: NavigationRequest? = nil,
        analyzer: DiskAnalyzer? = nil,
        collector: Collector = Collector(),
        onScanFinished: @escaping () -> Void = {}
    ) {
        self.rootPath = rootPath
        self.rootName = rootName
        self.navigationRequest = navigationRequest
        self.onScanFinished = onScanFinished
        self.totalUsedDiskSpace = totalUsedSpace
        self._analyzer = State(initialValue: analyzer ?? DiskAnalyzer(rootPath: rootPath))
        self._collector = State(initialValue: collector)
    }

    var body: some View {
        HSplitView {
            mainColumn
                .frame(minWidth: 340, idealWidth: 600, maxWidth: .infinity, maxHeight: .infinity)
            if showInspector {
                AnalysisInspector(
                    rootPath: rootPath, rootName: rootName, analyzer: analyzer, collector: collector, navigate: navigateLeavingSearch,
                    goBack: {
                        exitSearch()
                        goBack()
                    },
                    handleDrop: handleCollectorDrop
                ) { result in
                    guard hasInitiallyScanned else { return }
                    askForReviewIfDue { $0.recordCleanup(removedBytes: result.removedBytes) }
                    rescanFromTop()
                }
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
                        .accessibilityIdentifier("analysis.back")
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
                .accessibilityIdentifier("analysis.refresh")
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
            guard !hasInitiallyScanned else { return }
            hasInitiallyScanned = true
            scan(rootPath)
        }
        .task(id: analyzer.unavailability) {
            await rescanWhenResponding()
        }
        .onChange(of: analyzer.completionVersion) {
            recordSidebarFolderSizes()
            if let pendingReveal { reveal(pendingReveal) }
            if !analyzer.rootItems.isEmpty, !analyzer.needsFullDiskAccess {
                onScanFinished()
                A11y.announce(DurationFormatter.scanDuration(analyzer.scanDuration))
                askForReviewIfDue { $0.recordCompletedScan() }
            }
        }
        .onDisappear {
            quickLookURL = nil
            prepared = AnalysisListing()
            hasInitiallyScanned = false
            analyzer.cancelCurrentScan()
            scanAccess.endAccess(toPath: rootPath)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if analyzer.needsFullDiskAccess {
                scan(rootPath)
            }
        }
        .onChange(of: searchText) {
            if isSearchActive { exitDuplicates() }
            analyzer.updateSearch(query: searchText, scope: .all, excluding: collector.pathSet)
            selection.reset()
        }
        .onChange(of: collector.pathSet) { _, paths in
            if isSearchActive { analyzer.updateSearch(query: searchText, scope: .all, excluding: paths) }
        }
        .onChange(of: navigationRequest) { _, request in
            guard let request else { return }
            exitSearch()
            reveal(request.path)
        }
        .onChange(of: analyzer.displayVersion) {
            if analyzer.rootItems.isEmpty { prepared = AnalysisListing() }
            guard let pendingReveal, analyzer.isScanning else { return }
            reveal(pendingReveal)
        }
        .onChange(of: currentPath) {
            exitDuplicates()
            pendingReveal = nil
            metadataStore.removeAll()
            selection.reset(focusing: pendingFocus)
            pendingFocus = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: FileDragSource.filesMovedNotification)) { _ in
            refresh()
        }
        .modifier(AnalysisInput(
            searchPresented: $searchPresented, searchActive: { isSearchActive }, isPreviewing: { quickLookURL != nil },
            canGoBack: { parentPath != nil || showsDuplicates }, canGoForward: { history.canGoForward },
            goBack: goBack, goForward: goForward, perform: perform
        ))
        .environment(collector)
        .environment(drag)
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
        }
    }

    @ViewBuilder
    private var mainColumn: some View {
        VStack(spacing: 0) {
            if !analyzer.rootItems.isEmpty {
                AnalysisLayout(
                    analyzer: analyzer, collector: collector, metadataStore: metadataStore, selection: selection,
                    mode: mode, searchText: searchText, windowTitle: windowTitle, prepared: $prepared,
                    quickLookURL: $quickLookURL, sort: $sort, quickLook: quickLook, selectRow: selectRow,
                    openRow: openRow, keepOnly: keepOnly, exitDuplicates: exitDuplicates
                ) { pathBar }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .searchable(
                        text: $searchText,
                        isPresented: $searchPresented,
                        placement: .toolbar,
                        prompt: "Search"
                    )
                ScanStatusBar(
                    isScanning: analyzer.isScanning,
                    phase: analyzer.scan.progress.phase,
                    stepsCompleted: analyzer.scan.progress.stepsCompleted,
                    stepsTotal: analyzer.scan.progress.stepsTotal,
                    progressFraction: progressFraction,
                    scannedBytes: analyzer.scan.progress.scannedBytes,
                    itemsScanned: analyzer.scan.progress.itemsScanned,
                    scanStartDate: analyzer.scan.startDate,
                    scanDuration: analyzer.scanDuration
                ) {
                    if analyzer.scan.hasExclusions {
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
            } else if analyzer.isScanning || analyzer.isCheckingAvailability || analyzer.isPreparingDirectory {
                ProgressView("Preparing scan…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyStateView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var isSearchActive: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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

    private var focusedItem: FolderItem? { selection.focused(in: listing) }

    private func moveFocus(by offset: Int, extending: Bool) {
        let next = selection.move(by: offset, extending: extending, in: listing)
        if quickLookURL != nil, let path = next?.location.filePath {
            quickLookURL = URL(fileURLWithPath: path)
        }
    }

    private func openFocusedItem() {
        if let item = focusedItem { openRow(item) }
    }

    private func collectSelection() {
        let listing = listing
        var files = selection.files(in: listing)
        if files.isEmpty, let item = focusedItem, item.location == .purgeableSpace {
            files = [CollectedFile(item)]
        }
        guard !files.isEmpty else { return }
        let next = selection.nextFocus(after: files, in: listing)
        guard collect(files) else { return }
        selection.reset(focusing: next)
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
        var paths = selection.files(in: listing).map(\.path)
        if paths.isEmpty, let path = focusedItem?.location.filePath { paths = [path] }
        guard !paths.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
    }

    private func selectAllItems() {
        selection.selectAll(in: listing)
    }

    private func quickLook(_ item: FolderItem) {
        guard item.location.filePath != nil else { return }
        selection.reset(focusing: item.path)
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
        if let selected = selection.files(in: listing).first { return selected.url }
        guard let path = focusedItem?.location.filePath else { return nil }
        return URL(fileURLWithPath: path)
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

    private func selectRow(_ item: FolderItem) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        selection.select(item, in: listing, extending: modifiers.contains(.shift), toggling: modifiers.contains(.command))
    }

    private func openRow(_ item: FolderItem) {
        if isSearchActive {
            selection.reset()
            openSearchResult(item)
        } else if item.isDirectory {
            selection.reset()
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

    private func askForReviewIfDue(_ isDue: (ReviewPrompt) -> Bool) {
        guard ReviewPrompt.isAvailable, isDue(ReviewPrompt()) else { return }
        Task {
            try? await Task.sleep(for: .seconds(2))
            requestReview()
        }
    }

    private func handleCollectorDrop(_ files: [CollectedFile], at location: CGPoint) -> Bool {
        if drag.draggingOut != nil {
            drag.resolveDragOut(droppedAt: location)
            return true
        }
        return collect(files)
    }

    @discardableResult
    private func collect(_ files: [CollectedFile]) -> Bool {
        let expanded = files.flatMap { file in
            file.location == .purgeableSpace
                ? analyzer.cacheEntries
                : [file]
        }
        drag.flagDraggedProtected(nil)
        let allowed = expanded.filter { !ProtectedPaths.isProtected($0.path) }
        guard !allowed.isEmpty, collector.add(allowed) else { return false }
        let collected = collector.pathSet
        selection.remove(allowed.filter { collected.contains($0.path) })
        return true
    }

    private func refresh() {
        metadataStore.removeAll()
        scan(analyzer.currentLocation.filePath ?? rootPath)
    }

    private func rescanFromTop() {
        metadataStore.removeAll()
        history.reset()
        scan(rootPath)
    }

    private var progressFraction: Double? {
        guard totalUsedDiskSpace > 0 else { return nil }
        return min(1.0, Double(analyzer.scan.progress.scannedBytes) / Double(totalUsedDiskSpace))
    }

    private func scan(_ path: String) {
        guard hasInitiallyScanned else { return }
        analyzer.startScan(path) { [scanAccess, rootPath] in
            await scanAccess.beginAccessWithoutBlocking(toPath: rootPath)
        }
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
                scan(path)
                return
            }
        }
    }

    private var windowTitle: String {
        if currentPath == rootPath { return rootName }
        return analyzer.currentLocation.displayName
    }

    private var windowSubtitle: String {
        guard analyzer.displayedTotalBytes > 0 else {
            return analyzer.isScanning ? String(localized: "Scanning…") : ""
        }
        let count = analyzer.rootItems.count
        return "\(ByteFormatter.formatFileSize(analyzer.displayedTotalBytes)) · " + String(localized: "\(count) items")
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
                    scan(rootPath)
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
                    scan(rootPath)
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
            return
        }
        if analyzer.navigateToPath(path) {
            history.didNavigate(to: path)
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
        let origin = analyzer.currentLocation
        guard showContents(of: parentPath) else { return }
        history.didGoBack(from: origin.id)
        pendingFocus = NavigationHistory.childLeading(to: origin.id, from: parentPath)
            ?? (origin.filePath == nil ? origin.id : nil)
    }

    private func goForward() {
        guard let target = history.forwardTarget, target != currentPath else { return }
        guard showContents(of: target) else { return }
        _ = history.goForward()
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
        selection.reset()
        analyzer.findDuplicates(in: currentPath)
    }

    private func exitDuplicates() {
        guard showsDuplicates else { return }
        selection.reset()
        analyzer.duplicates.clear()
    }

    private func keepOnly(_ item: FolderItem, in group: DuplicateGroup) {
        let added = collector.addDuplicates(in: group, keeping: item.path)
        if !added.isEmpty { selection.remove(added) }
    }

    private func navigateLeavingSearch(to path: String) {
        exitSearch()
        navigateToPath(path)
    }

    private func navigateToPath(_ path: String) {
        guard path != currentPath else { return }
        let origin = currentPath
        guard showContents(of: path) else { return }
        history.didNavigate(to: path)
        pendingFocus = NavigationHistory.childLeading(to: origin, from: path)
    }

    private func showContents(of path: String) -> Bool {
        if analyzer.navigateToPath(path) { return true }
        guard !analyzer.isScanning, StorageLocation(id: path).filePath != nil else { return false }
        scan(path)
        return true
    }
}

#Preview {
    NavigationSplitView {
        EmptyView()
    } detail: {
        DiskAnalysisView(rootPath: "/", totalUsedSpace: 500_000_000_000)
    }
}
