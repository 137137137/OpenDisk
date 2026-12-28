import Foundation
import Observation
import OSLog

/// Owns the snapshot and presentation state for one analysis view.
///
/// ``ScanSession`` controls the scan lifecycle. The analyzer turns each snapshot into
/// a directory listing and chart, which can finish independently. During a rescan of
/// the same root, the previous snapshot can remain visible.
@MainActor
@Observable
final class DiskAnalyzer {
    let scan: ScanSession
    private let skeleton: @Sendable (String) async -> DirectoryListing?
    let search = SearchSession()
    let duplicates = DuplicateSession()

    private(set) var currentLocation: StorageLocation
    private(set) var rootItems: [FolderItem] = []
    private(set) var chartRoot: ChartItem?
    private(set) var displayedTotalBytes: Int64 = 0
    /// Changes whenever the displayed listing is published or cleared, including for partial results.
    private(set) var displayVersion = 0
    /// Advances when the listing for a completed scan is published.
    ///
    /// Use this for once-per-scan actions. Chart rendering and search indexing may still be pending.
    private(set) var completionVersion = 0
    private(set) var isPreparingDirectory = false
    private(set) var cacheEntries: [CollectedFile] = []
    private(set) var hiddenSpace: HiddenSpace?
    private let measureHiddenSpace: HiddenSpace.Measure
    @ObservationIgnored private var hiddenSpaceTask: Task<Void, Never>?
    private var snapshot: ScanResult?
    @ObservationIgnored private var duplicatesToReopen: String?
    @ObservationIgnored private var duplicateTotal: DuplicateTotal?
    @ObservationIgnored private var estimateTask: Task<Void, Never>?
    private var resultIsPartial = false
    @ObservationIgnored private var displayTask: Task<Void, Never>?
    @ObservationIgnored private var chartTask: Task<Void, Never>?
    @ObservationIgnored private var skeletonTask: Task<Void, Never>?
    @ObservationIgnored private var awaitingCompletion = false

    init(
        rootPath: String = "/", scanner: any DiskScanning = ScanEngine(),
        skeleton: @escaping @Sendable (String) async -> DirectoryListing? = DirectoryListing.skeleton(forRoot:),
        measureHiddenSpace: @escaping HiddenSpace.Measure = HiddenSpace.measure
    ) {
        self.measureHiddenSpace = measureHiddenSpace
        scan = ScanSession(scanner: scanner)
        self.skeleton = skeleton
        currentLocation = .file(rootPath)
        duplicates.onComplete = { [weak self] path, groups in
            guard let self, path == self.snapshot?.rootPath else { return }
            self.estimateTask?.cancel()
            self.showDuplicateTotal(DuplicateTotal(
                bytes: groups.reduce(0) { $0 + $1.reclaimableBytes }, isEstimate: false
            ))
        }
    }

    var currentPath: String { currentLocation.id }
    var isScanning: Bool { scan.state == .scanning }
    var isCheckingAvailability: Bool { scan.state == .checkingAvailability }
    var needsFullDiskAccess: Bool { scan.state == .permissionRequired }
    var unavailability: VolumeAvailability? { scan.unavailability }
    var unreadableDirectories: Int { snapshot?.unreadableDirectories ?? 0 }
    var scanDuration: TimeInterval { scan.duration }

    /// Supersedes the current scan and starts preparing access to the requested root.
    ///
    /// - Returns: The scan task. Await `scanDirectory(_:)` instead when the caller also
    ///   needs to wait for pending directory preparation.
    @discardableResult
    func startScan(
        _ path: String, prepare: @escaping @MainActor () async -> Bool = { true }
    ) -> Task<Void, Never> {
        let reopened = snapshot?.rootPath == path ? duplicates.path : nil
        cancelRelatedWork()
        if snapshot?.rootPath != path {
            clearSnapshot(at: path)
        }
        if let reopened {
            duplicates.wait(for: reopened)
            duplicatesToReopen = reopened
        }
        return scan.start(path: path, prepare: prepare) { [weak self] update in
            guard let self else { return }
            switch update {
            case .cancelled:
                self.cancelRelatedWork()
            case .failed:
                self.duplicatesToReopen = nil
                self.duplicates.clear()
                self.search.reset()
                self.clearSnapshot(at: path)
            case .started:
                if self.currentLocation != .file(path) {
                    self.clearDisplay()
                    self.currentLocation = .file(path)
                }
                if self.snapshot != nil {
                    self.refreshDisplayedItems()
                } else {
                    self.showSkeleton(at: path)
                }
            case .partial(let tree):
                self.receive(ScanResult(rootPath: path, tree: tree), partial: true)
            case .finished(let result):
                self.awaitingCompletion = true
                self.receive(result, partial: false)
                if let reopened = self.duplicatesToReopen {
                    self.duplicatesToReopen = nil
                    if self.duplicates.path == reopened, !self.findDuplicates(in: reopened) { self.duplicates.clear() }
                }
            }
        }
    }

    func scanDirectory(_ path: String) async {
        guard !Task.isCancelled else { return }
        let task = startScan(path)
        await withTaskCancellationHandler {
            await task.value
            if !task.isCancelled { await displayTask?.value }
        } onCancel: {
            task.cancel()
        }
    }

    func cancelCurrentScan() {
        scan.cancel()
        cancelRelatedWork()
    }

    private func cancelRelatedWork() {
        awaitingCompletion = false
        duplicatesToReopen = nil
        estimateTask?.cancel()
        hiddenSpaceTask?.cancel()
        hiddenSpace = nil
        skeletonTask?.cancel()
        skeletonTask = nil
        cancelDisplay()
        search.reset()
        duplicates.clear()
    }

    private func cancelDisplay() {
        displayTask?.cancel()
        displayTask = nil
        chartTask?.cancel()
        chartTask = nil
        isPreparingDirectory = false
    }

    private func clearSnapshot(at path: String) {
        cancelDisplay()
        snapshot = nil
        duplicateTotal = nil
        resultIsPartial = false
        currentLocation = .file(path)
        cacheEntries = []
        clearDisplay()
    }

    private func clearDisplay() {
        rootItems = []
        chartRoot = nil
        displayedTotalBytes = 0
        displayVersion &+= 1
    }

    private func showSkeleton(at path: String) {
        skeletonTask = Task { [weak self, skeleton] in
            guard let listing = await skeleton(path), let self, !Task.isCancelled,
                  self.isScanning, self.snapshot == nil else { return }
            self.publish(listing, node: FileTree.rootID)
        }
    }

    private func receive(_ result: ScanResult, partial: Bool) {
        skeletonTask?.cancel()
        skeletonTask = nil
        snapshot = result
        resultIsPartial = partial
        refreshDisplayedItems()
        search.receive(result.tree, partial: partial)
    }

    @discardableResult
    func navigateToPath(_ path: String) -> Bool {
        let location = StorageLocation(id: path)
        switch location {
        case .purgeableSpace, .hiddenSpace:
            guard hasBreakdown(location) else { return false }
            cancelDisplay()
            currentLocation = location
            if awaitingCompletion {
                clearDisplay()
                refreshDisplayedItems()
            } else {
                displayBreakdown()
            }
        case .file(let path):
            guard let snapshot, let node = nodeID(forPath: path), snapshot.tree.isDirectory(node) else { return false }
            currentLocation = location
            display(snapshot, node: node)
            prioritize(path)
        case .duplicateFiles, .freeSpace, .systemPurgeable, .otherVolume, .unreadableSpace, .invalid:
            return false
        }
        return true
    }

    func prioritize(_ path: String) {
        scan.focus(on: path == snapshot?.rootPath ? nil : path)
    }

    func size(ofPath path: String) -> Int64? {
        guard let node = nodeID(forPath: path) else { return nil }
        return snapshot?.tree.size(of: node)
    }

    private func nodeID(forPath path: String) -> FileTree.NodeID? {
        guard let snapshot, StorageLocation(id: path).filePath != nil else { return nil }
        return snapshot.tree.nodeID(forPath: path, rootPath: snapshot.rootPath)
    }

    private func refreshDisplayedItems() {
        guard let snapshot else { return }
        if currentLocation.filePath == nil {
            display(snapshot, node: FileTree.rootID)
        } else if let node = nodeID(forPath: currentPath), snapshot.tree.isDirectory(node) {
            display(snapshot, node: node)
        } else if resultIsPartial {
            cancelDisplay()
        } else {
            clearDisplay()
            currentLocation = .file(snapshot.rootPath)
            display(snapshot, node: FileTree.rootID)
        }
    }

    private func display(_ result: ScanResult, node: FileTree.NodeID) {
        cancelDisplay()
        let path = currentPath
        let partial = resultIsPartial
        let tree = result.tree
        if currentLocation.filePath != nil {
            prepareChart(tree, node: node, name: currentLocation.displayName, path: path)
        }

        displayListing(result, node: node, partial: partial)
    }

    private func prepareChart(_ tree: FileTree, node: FileTree.NodeID, name: String, path: String) {
        chartTask = Task { [weak self] in
            do {
                let chart = try await inBackground {
                    try ChartItem.build(from: tree, at: node, name: name, path: path)
                }
                guard !Task.isCancelled else { return }
                self?.chartRoot = chart
                self?.chartTask = nil
            } catch is CancellationError {
                return
            } catch {
                Diagnostics.scanning.error("Chart preparation failed, code \((error as NSError).code)")
            }
        }
    }

    private func displayListing(_ result: ScanResult, node: FileTree.NodeID, partial: Bool) {
        if result.tree.nodeCount <= 512, let listing = try? DirectoryListing.build(result: result, node: node, partial: partial) {
            publish(listing, node: node)
            return
        }
        isPreparingDirectory = true
        displayTask = Task { [weak self] in
            do {
                let listing = try await inBackground {
                    try DirectoryListing.build(result: result, node: node, partial: partial)
                }
                guard !Task.isCancelled else { return }
                self?.publish(listing, node: node)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.isPreparingDirectory = false
                Diagnostics.scanning.error("Directory preparation failed, code \((error as NSError).code)")
            }
        }
    }

    private func publish(_ listing: DirectoryListing, node: FileTree.NodeID) {
        displayTask = nil
        isPreparingDirectory = false
        if node == FileTree.rootID { cacheEntries = listing.caches }
        if hasBreakdown(currentLocation) {
            displayBreakdown()
        } else {
            if currentLocation.filePath == nil, let snapshot {
                currentLocation = .file(snapshot.rootPath)
                prepareChart(snapshot.tree, node: node, name: currentLocation.displayName, path: currentPath)
            }
            rootItems = listing.items
            if node == FileTree.rootID { placeHiddenSpace() }
            if let duplicateTotal, rootItems.contains(where: { $0.location == .duplicateFiles }) {
                DirectoryListing.placeDuplicates(duplicateTotal, in: &rootItems)
            }
            displayedTotalBytes = listing.total
            displayVersion &+= 1
        }
        if awaitingCompletion {
            awaitingCompletion = false
            completionVersion &+= 1
            estimateDuplicates()
            findHiddenSpace()
        }
    }

    private func estimateDuplicates() {
        guard let snapshot, !resultIsPartial,
              VolumeAttributes.isOnDiskFileSystemWithoutWaiting(snapshot.rootPath) else { return }
        let tree = snapshot.tree
        estimateTask?.cancel()
        estimateTask = Task(priority: .utility) { [weak self] in
            guard let candidates = try? await inBackground({ DuplicateFinder.candidates(in: tree, under: FileTree.rootID) }),
                  let bytes = try? await DuplicateFinder.estimateReclaimableBytes(among: candidates),
                  let self, !Task.isCancelled, self.duplicateTotal?.isEstimate != false else { return }
            self.showDuplicateTotal(DuplicateTotal(bytes: bytes, isEstimate: true))
        }
    }

    private func showDuplicateTotal(_ total: DuplicateTotal) {
        duplicateTotal = total
        guard rootItems.contains(where: { $0.location == .duplicateFiles }) else { return }
        DirectoryListing.placeDuplicates(total, in: &rootItems)
        displayVersion &+= 1
    }

    private func findHiddenSpace() {
        guard let snapshot, !resultIsPartial else { return }
        let measure = measureHiddenSpace
        let scannedBytes = scan.hasExclusions ? nil : snapshot.tree.size(of: FileTree.rootID)
        hiddenSpaceTask?.cancel()
        hiddenSpaceTask = Task { [weak self] in
            let found = await measure(HiddenSpace.Request(
                rootPath: snapshot.rootPath, scannedBytes: scannedBytes,
                unreadableDirectories: snapshot.unreadableDirectories
            ))
            guard let self, let found, !Task.isCancelled else { return }
            self.hiddenSpace = found
            if self.currentLocation == .purgeableSpace {
                self.displayBreakdown()
            } else if self.currentLocation == .file(snapshot.rootPath), !self.rootItems.isEmpty {
                self.placeHiddenSpace()
                self.displayVersion &+= 1
            }
        }
    }

    private func placeHiddenSpace() {
        guard let hiddenSpace else { return }
        DirectoryListing.placePurgeable(caches: cacheEntries, system: hiddenSpace.purgeableBytes, in: &rootItems)
        DirectoryListing.placeHidden(hiddenSpace.items, in: &rootItems)
    }

    private func breakdown(of location: StorageLocation) -> [FolderItem] {
        switch location {
        case .purgeableSpace:
            cacheEntries.map {
                FolderItem(name: $0.name, path: $0.path, size: $0.size, isDirectory: true, itemCount: 0)
            } + [hiddenSpace?.purgeableItem].compactMap { $0 }
        case .hiddenSpace: hiddenSpace?.items ?? []
        default: []
        }
    }

    private func hasBreakdown(_ location: StorageLocation) -> Bool { !breakdown(of: location).isEmpty }

    private func displayBreakdown() {
        let items = breakdown(of: currentLocation).sorted { lhs, rhs in
            if lhs.size == rhs.size { return lhs.name < rhs.name }
            return lhs.size > rhs.size
        }
        rootItems = items
        displayedTotalBytes = items.reduce(0) { $0 + $1.size }
        displayVersion &+= 1
        chartRoot = breakdownChart(items: items, total: displayedTotalBytes)
    }

    private func breakdownChart(items: [FolderItem], total: Int64) -> ChartItem? {
        guard total > 0 else { return nil }
        var children: [ChartItem] = []
        var cursor = 0.0
        for item in items {
            let share = Double(item.size) / Double(total) * 100
            children.append(ChartItem(
                name: item.name, path: item.path, size: item.size,
                depth: 1, relStart: cursor, relSize: share,
                fractionOfRoot: share / 100,
                kind: item.location.filePath == nil ? .synthetic : (item.isDirectory ? .directory : .file),
                hasHiddenChildren: false, children: []
            ))
            cursor += share
        }
        return ChartItem(
            name: currentLocation.displayName, path: currentLocation.id,
            size: total, depth: 0, relStart: 0, relSize: 100,
            fractionOfRoot: 1, kind: .synthetic,
            hasHiddenChildren: false, children: children
        )
    }

    var canFindDuplicates: Bool {
        scan.state == .completed && !resultIsPartial && snapshot != nil && currentLocation.filePath != nil
    }

    @discardableResult
    func findDuplicates(in path: String) -> Bool {
        guard canFindDuplicates, let snapshot, let node = nodeID(forPath: path) else { return false }
        duplicates.start(tree: snapshot.tree, node: node, path: path)
        return true
    }

    func updateSearch(query: String, scope: SearchScope, excluding paths: Set<String> = []) {
        search.update(query: query, scope: scope, excluding: paths, snapshot: snapshot, partial: resultIsPartial)
    }
}
