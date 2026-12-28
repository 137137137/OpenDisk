import AppKit
import StoreKit
import SwiftUI

struct DiskAnalysisView: View {
    let rootPath: String
    let rootName: String
    let navigationRequest: NavigationRequest?
    let onScanFinished: () -> Void

    @Environment(ScanAccess.self) var scanAccess
    @Environment(\.sidebarFolders) var sidebarFolders
    @Environment(\.requestReview) var requestReview
    @State var pendingReveal: String?
    @State var analyzer: DiskAnalyzer
    @State var collector: Collector
    @State var drag = CollectorDrag()
    @State var chartHover = ChartHover()
    @Environment(\.controlActiveState) private var controlActiveState
    var currentPath: String { analyzer.currentPath }
    @State var history = NavigationHistory()
    @State var pendingFocus: String?
    @State var hasInitiallyScanned = false
    @State var searchText = ""
    @State var searchPresented = false
    @State var selection = AnalysisSelection()
    @State var prepared = AnalysisListing()
    @State var quickLookURL: URL?
    @State var sort = FileListSort()
    @State var metadataStore = FileMetadataStore()
    let totalUsedDiskSpace: Int64
    @AppStorage("inspector_visible") private var showInspector = true
    @AppStorage(ChartStyle.defaultsKey) var chartStyle = ChartStyle.rings
    @AppStorage(ListScale.defaultsKey) private var listScaleLevel = ListScale.defaultLevel
    var showsDuplicates: Bool { analyzer.duplicates.path != nil }
    var mode: AnalysisListing.Mode { showsDuplicates ? .duplicates : (isSearchActive ? .search : .directory) }
    var listing: AnalysisListing {
        guard !analyzer.rootItems.isEmpty,
              prepared.matches(path: currentPath, mode: mode, version: mode.version(in: analyzer)) else {
            return AnalysisListing()
        }
        return prepared
    }

    private func chartStyleToggle(_ title: LocalizedStringKey, systemImage: String, style: ChartStyle) -> some View {
        Toggle(isOn: Binding(get: { chartStyle == style }, set: { _ in chartStyle = style })) {
            if chartStyle == style, showInspector, controlActiveState != .inactive {
                Label(title, systemImage: systemImage).foregroundStyle(.white)
            } else {
                Label(title, systemImage: systemImage)
            }
        }
        .tint(.accentColor)
        .help(title)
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
                ControlGroup("Chart style") {
                    chartStyleToggle("Rings", systemImage: "chart.pie", style: .rings)
                    chartStyleToggle("Treemap", systemImage: "rectangle.3.group", style: .treemap)
                }
                .disabled(!showInspector)
                .accessibilityIdentifier("analysis.chartStyle")
            }
            ToolbarItem(placement: .primaryAction) {
                Toggle(
                    "Duplicates", systemImage: "square.on.square.dashed",
                    isOn: Binding(get: { showsDuplicates }, set: { _ in toggleDuplicates() })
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
            collector.duplicateGroups = { [analyzer] in analyzer.duplicates.groups }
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
        .environment(chartHover)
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
}

#Preview {
    NavigationSplitView {
        EmptyView()
    } detail: {
        DiskAnalysisView(rootPath: "/", totalUsedSpace: 500_000_000_000)
    }
}
