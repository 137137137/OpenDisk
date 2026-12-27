import Darwin
import Foundation

/// Builds a scan snapshot by replaying reliable filesystem changes or traversing the volume.
///
/// An older cached tree may be shown while a full scan runs. Only the returned result
/// represents the completed scan.
final class ScanEngine: DiskScanning {
    private static let progressInterval: Duration = .milliseconds(33)
    private static let minPartialSnapshotInterval: Duration = .milliseconds(500)
    private static let maxPartialSnapshotInterval: Duration = .seconds(15)
    private static let snapshotBackoffMultiplier = 16

    private static let processTuning: Void = {
        setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT)
        var limits = rlimit()
        if getrlimit(RLIMIT_NOFILE, &limits) == 0 {
            limits.rlim_cur = min(65_536, limits.rlim_max)
            setrlimit(RLIMIT_NOFILE, &limits)
        }
    }()

    private let scanFocus = ScanFocus()

    func focus(on path: String?) {
        scanFocus.focus(on: path)
    }

    func availability(of path: String) async -> VolumeAvailability {
        let timeout = VolumeAttributes.isOnDiskFileSystemWithoutWaiting(path) ? nil : VolumeProbe.timeout
        return await VolumeProbe.shared.availability(ofPath: path, timeout: timeout)
    }

    func scan(
        path: String,
        onEvent: @escaping @Sendable (ScanEvent) -> Void
    ) async -> ScanResult {
        _ = Self.processTuning

        let exclusions = ScanExclusions.stored()
        let metrics = ScanMetrics()
        let cancellation = CancellationFlag()
        let assembler = PartialResultAssembler()

        let progressTask = Task {
            var lastEmitted: ScanProgress?
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.progressInterval)
                guard !Task.isCancelled else { break }
                let snapshot = metrics.snapshot()
                guard snapshot != lastEmitted else { continue }
                lastEmitted = snapshot
                onEvent(.progress(snapshot))
            }
        }

        let snapshotQueue = DispatchQueue(
            label: "OpenDisk.ScanEngine.partials", qos: .userInitiated
        )
        let partialTask = Task {
            var sequence = 0
            var interval = Self.minPartialSnapshotInterval
            let clock = ContinuousClock()
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { break }
                let assembleStart = clock.now
                let tree: FileTree? = await withCheckedContinuation { continuation in
                    snapshotQueue.async { continuation.resume(returning: assembler.assemble()) }
                }
                interval = min(
                    Self.maxPartialSnapshotInterval,
                    max(
                        Self.minPartialSnapshotInterval,
                        (clock.now - assembleStart) * Self.snapshotBackoffMultiplier
                    )
                )
                guard let tree, !Task.isCancelled else { continue }
                sequence += 1
                onEvent(.partial(PartialScanResult(sequence: sequence, tree: tree)))
            }
        }

        defer {
            progressTask.cancel()
            partialTask.cancel()
            onEvent(.progress(metrics.snapshot()))
        }

        let tree = await withTaskCancellationHandler {
            await Self.performScan(
                path: path, focus: scanFocus, exclusions: exclusions, metrics: metrics,
                cancellation: cancellation, assembler: assembler
            )
        } onCancel: {
            cancellation.cancel()
        }

        metrics.reset(bytes: tree.size(of: FileTree.rootID), items: tree.itemCount)
        return ScanResult(
            rootPath: path, tree: tree,
            unreadableDirectories: tree.unreadableDirectories.count
        )
    }

    private static let offloadQueue = DispatchQueue(
        label: "OpenDisk.ScanEngine.offload",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func offload<T: Sendable>(
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            offloadQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private static func performScan(
        path: String,
        focus: ScanFocus,
        exclusions: ScanExclusions,
        metrics: ScanMetrics,
        cancellation: CancellationFlag,
        assembler: PartialResultAssembler
    ) async -> FileTree {
        let isCancelled: @Sendable () -> Bool = { cancellation.isCancelled }

        if path == "/" {
            return await scanBootVolumeGroup(
                focus: focus, exclusions: exclusions, metrics: metrics, isCancelled: isCancelled, assembler: assembler
            )
        }

        let scanPath = resolveDataVolumeAlias(path)
        let subtreeKey = "subtree"
        assembler.setComposer { trees in
            var tree = trees[subtreeKey] ?? FileTree(rootName: path)
            tree.rollUpDirectorySizes()
            return tree
        }

        let scanned = await scanRootTreeUsingCache(
            path: scanPath, rootName: path,
            allowedDevices: subtreeAllowedDevices(forScanRoot: scanPath),
            focus: focus, exclusions: exclusions, metrics: metrics, isCancelled: isCancelled,
            registerPartial: { assembler.register(subtreeKey, provider: $0) }
        )
        return await offload {
            var tree = scanned
            tree.rollUpDirectorySizes()
            return tree
        }
    }

    private static func resolveDataVolumeAlias(_ path: String) -> String {
        guard !FileManager.default.fileExists(atPath: path) else { return path }
        let dataPath = DataVolume.mountPoint + path
        return FileManager.default.fileExists(atPath: dataPath) ? dataPath : path
    }

    static func traverse(
        path: String,
        rootName: String,
        allowedDevices: Set<dev_t>? = nil,
        focus: ScanFocus? = nil,
        exclusions: ScanExclusions,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool,
        registerPartial: @escaping @Sendable (@escaping PartialTreeProvider) -> Void = { _ in }
    ) async -> FileTree {
        await TraversalScanner.scan(
            path: path, rootName: rootName, allowedDevices: allowedDevices,
            workerCount: VolumeAttributes.isVolumeRoot(path)
                ? TraversalScanner.volumeWorkerCount
                : TraversalScanner.subtreeWorkerCount,
            focus: focus, exclusions: exclusions, metrics: metrics, isCancelled: isCancelled,
            onPartialTreeAvailable: registerPartial
        )
    }
}
