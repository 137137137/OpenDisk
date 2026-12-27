import Darwin
import Foundation
import OSLog

extension ScanEngine {
    static func scanRootTreeUsingCache(
        path: String,
        rootName: String,
        allowedDevices: Set<dev_t>,
        focus: ScanFocus? = nil,
        exclusions: ScanExclusions,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool,
        registerPartial: @escaping @Sendable (@escaping PartialTreeProvider) -> Void
    ) async -> FileTree {
        let startEventID = FSEventsChangeJournal.currentEventID
        let startedAt = Date()
        var showsCachedTree = false

        if let snapshot = ScanCache.open(forRoot: path, exclusions: exclusions) {
            let header = snapshot.header
            let cacheAge = startedAt.timeIntervalSince(header.capturedAt)
            if cacheAge > maxReplayAge {
                Diagnostics.scanning.debug("Full scan because the cached snapshot is too old")
                showsCachedTree = true
                Task.detached(priority: .userInitiated) {
                    guard !isCancelled(), let cached = snapshot.entry(),
                          cached.tree.name(of: FileTree.rootID) == rootName,
                          !isCancelled()
                    else { return }
                    let tree = cached.tree
                    registerPartial { tree }
                }
            } else {
                metrics.setPhase(.checkingChanges)
                async let pendingChanges = FSEventsChangeJournal.changes(
                    since: header.eventID, under: path,
                    timeout: replayTimeBudget(
                        expectedFullScanSeconds: header.fullScanSeconds > 0
                            ? header.fullScanSeconds
                            : Double(snapshot.fileBytes) / 10_000_000
                    )
                )
                let cached = await offload { snapshot.entry() }
                if let cached, cached.tree.name(of: FileTree.rootID) == rootName {
                    let live = Mutex(cached.tree)
                    registerPartial { live.withLock { $0 } }
                    showsCachedTree = true
                    let changes = await pendingChanges
                    metrics.setPhase(changes == nil ? .scanning : .applyingChanges)
                    if let changes {
                        let applied = await IncrementalUpdater.apply(
                            changes, to: live, rootPath: path,
                            allowedDevices: allowedDevices, exclusions: exclusions,
                            newInodesSince: header.capturedAt,
                            metrics: metrics, isCancelled: isCancelled
                        )
                        if applied && !isCancelled() {
                            let tree = live.withLock { $0 }
                            metrics.reset(
                                bytes: tree.size(of: FileTree.rootID), items: tree.itemCount
                            )
                            metrics.setPhase(.scanning)
                            saveCacheInBackground(tree: tree, rootPath: path, exclusions: exclusions, header: ScanCache.Header(
                                eventID: startEventID, capturedAt: startedAt,
                                fullScanSeconds: header.fullScanSeconds
                            ))
                            return tree
                        }
                        if !isCancelled() {
                            Diagnostics.scanning.notice("Full scan because incremental validation failed")
                        }
                    }
                } else {
                    Diagnostics.scanning.notice("Full scan because the cached tree could not be restored")
                    _ = await pendingChanges
                    metrics.setPhase(.scanning)
                }
            }
        }

        if isCancelled() { return FileTree(rootName: rootName) }
        metrics.reset()
        metrics.setPhase(.scanning)

        let traversalPartials: @Sendable (@escaping PartialTreeProvider) -> Void
        if showsCachedTree {
            traversalPartials = { _ in }
        } else {
            traversalPartials = registerPartial
        }

        let clock = ContinuousClock()
        let traversalStart = clock.now
        let tree = await traverse(
            path: path, rootName: rootName, allowedDevices: allowedDevices,
            focus: focus, exclusions: exclusions, metrics: metrics, isCancelled: isCancelled,
            registerPartial: traversalPartials
        )
        if !isCancelled() {
            saveCacheInBackground(tree: tree, rootPath: path, exclusions: exclusions, header: ScanCache.Header(
                eventID: startEventID, capturedAt: startedAt,
                fullScanSeconds: (clock.now - traversalStart) / .seconds(1)
            ))
        }
        return tree
    }

    private static let maxReplayAge: TimeInterval = 6 * 60 * 60

    private static func replayTimeBudget(expectedFullScanSeconds: TimeInterval) -> TimeInterval {
        min(30, max(2, expectedFullScanSeconds * 0.5))
    }

    private static func saveCacheInBackground(
        tree: FileTree, rootPath: String, exclusions: ScanExclusions, header: ScanCache.Header
    ) {
        DispatchQueue.global(qos: .utility).async {
            ScanCache.save(tree: tree, forRoot: rootPath, exclusions: exclusions, header: header)
        }
    }
}
