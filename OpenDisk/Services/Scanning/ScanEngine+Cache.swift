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
                return await updateWhileScanning(
                    snapshot: snapshot, path: path, rootName: rootName, allowedDevices: allowedDevices,
                    focus: focus, exclusions: exclusions, metrics: metrics, isCancelled: isCancelled,
                    registerPartial: registerPartial, startEventID: startEventID, startedAt: startedAt
                )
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

    private enum Finish: Sendable {
        case updated(FileTree)
        case scanned(FileTree, seconds: Double)
    }

    private static func updateWhileScanning(
        snapshot: ScanCache.Snapshot,
        path: String,
        rootName: String,
        allowedDevices: Set<dev_t>,
        focus: ScanFocus?,
        exclusions: ScanExclusions,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool,
        registerPartial: @escaping @Sendable (@escaping PartialTreeProvider) -> Void,
        startEventID: UInt64,
        startedAt: Date
    ) async -> FileTree {
        let header = snapshot.header
        let winner = FirstResult<Finish>()
        let stopUpdate = CancellationFlag()
        let stopScan = CancellationFlag()
        let updateMetrics = ScanMetrics()
        let scanMetrics = ScanMetrics()
        let isUpdating = Mutex(true)
        let scanPartial = Mutex<PartialTreeProvider?>(nil)
        updateMetrics.setPhase(.checkingChanges)

        let relay = Task {
            while !Task.isCancelled {
                metrics.set(isUpdating.withLock { $0 } ? updateMetrics.snapshot() : scanMetrics.snapshot())
                try? await Task.sleep(for: .milliseconds(33))
            }
        }

        Task.detached(priority: .userInitiated) {
            let clock = ContinuousClock()
            let start = clock.now
            let tree = await traverse(
                path: path, rootName: rootName, allowedDevices: allowedDevices,
                focus: focus, exclusions: exclusions, metrics: scanMetrics,
                isCancelled: { isCancelled() || stopScan.isCancelled },
                registerPartial: { provider in scanPartial.withLock { $0 = provider } }
            )
            guard !stopScan.isCancelled else { return }
            winner.offer(.scanned(tree, seconds: (clock.now - start) / .seconds(1)))
        }

        Task.detached(priority: .userInitiated) {
            let cancelled: @Sendable () -> Bool = { isCancelled() || stopUpdate.isCancelled }
            async let pendingChanges = FSEventsChangeJournal.changes(
                since: header.eventID, under: path,
                timeout: replayTimeBudget(
                    expectedFullScanSeconds: header.fullScanSeconds > 0
                        ? header.fullScanSeconds
                        : Double(snapshot.fileBytes) / 10_000_000
                )
            )
            let cached = await offload { snapshot.entry() }
            var updated: FileTree?
            var showsCachedTree = false
            if let cached, cached.tree.name(of: FileTree.rootID) == rootName {
                let live = Mutex(cached.tree)
                if !cancelled() {
                    registerPartial { live.withLock { $0 } }
                    showsCachedTree = true
                }
                if let changes = await pendingChanges, !cancelled() {
                    updateMetrics.setPhase(.applyingChanges)
                    let applied = await IncrementalUpdater.apply(
                        changes, to: live, rootPath: path,
                        allowedDevices: allowedDevices, exclusions: exclusions,
                        newInodesSince: header.capturedAt,
                        metrics: updateMetrics, isCancelled: cancelled
                    )
                    if applied && !cancelled() {
                        updated = live.withLock { $0 }
                    } else if !cancelled() {
                        Diagnostics.scanning.notice("Full scan because incremental validation failed")
                    }
                }
            } else {
                Diagnostics.scanning.notice("Full scan because the cached tree could not be restored")
                _ = await pendingChanges
            }
            if let updated {
                winner.offer(.updated(updated))
                return
            }
            if !showsCachedTree, !cancelled(), let provider = scanPartial.withLock({ $0 }) {
                registerPartial(provider)
            }
            isUpdating.withLock { $0 = false }
        }

        let finish = await winner.value()
        relay.cancel()
        await relay.value
        switch finish {
        case .updated(let tree):
            stopScan.cancel()
            metrics.reset(bytes: tree.size(of: FileTree.rootID), items: tree.itemCount)
            metrics.setPhase(.scanning)
            if !isCancelled() {
                saveCacheInBackground(tree: tree, rootPath: path, exclusions: exclusions, header: ScanCache.Header(
                    eventID: startEventID, capturedAt: startedAt,
                    fullScanSeconds: header.fullScanSeconds
                ))
            }
            return tree
        case .scanned(let tree, let seconds):
            stopUpdate.cancel()
            metrics.set(scanMetrics.snapshot())
            if !isCancelled() {
                saveCacheInBackground(tree: tree, rootPath: path, exclusions: exclusions, header: ScanCache.Header(
                    eventID: startEventID, capturedAt: startedAt, fullScanSeconds: seconds
                ))
            }
            return tree
        }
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
