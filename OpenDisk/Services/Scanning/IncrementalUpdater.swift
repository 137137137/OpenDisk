import Darwin
import Foundation

enum IncrementalUpdater {
    /// Reconciles a cached tree with filesystem changes in place.
    ///
    /// - Returns: Whether replay completed consistently. On failure or cancellation the tree
    ///   may already be partially updated. Discard it and run a full scan if still requested.
    static func apply(
        _ changes: FSEventsChangeJournal.Changes,
        to tree: borrowing Mutex<FileTree>,
        rootPath: String,
        allowedDevices: Set<dev_t>,
        exclusions: ScanExclusions = .none,
        newInodesSince capturedAt: Date,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> Bool {
        guard tree.withLock({ $0.fileID(of: FileTree.rootID) }) == VolumeAttributes.fileID(ofPath: rootPath)
        else { return false }

        let reader = BulkDirectoryReader()
        let hardLinks = HardLinkPolicy(
            known: tree.withLock { $0.hardLinkKeys }, capturedAt: capturedAt
        )

        metrics.beginSteps(
            total: changes.changedDirectories.count + changes.subtreesToRescan.count + 1
        )

        let listings = await readDirectories(
            changes.changedDirectories, allowedDevices: allowedDevices, isCancelled: isCancelled
        )
        for (directoryPath, listing) in zip(changes.changedDirectories, listings) {
            if isCancelled() { return false }
            let consistent = await updateDirectory(
                at: directoryPath, rootPath: rootPath, listing: listing,
                tree: tree, reader: reader, allowedDevices: allowedDevices,
                exclusions: exclusions, hardLinks: hardLinks,
                metrics: metrics, isCancelled: isCancelled
            )
            guard consistent else { return false }
            metrics.completeStep()
        }

        for subtreePath in changes.subtreesToRescan {
            if isCancelled() { return false }
            let consistent = await rescanSubtree(
                at: subtreePath, rootPath: rootPath,
                tree: tree, allowedDevices: allowedDevices,
                exclusions: exclusions, hardLinks: hardLinks,
                metrics: metrics, isCancelled: isCancelled
            )
            guard consistent else { return false }
            metrics.completeStep()
        }

        let retried = await retryUnreadableDirectories(
            in: tree, rootPath: rootPath, reader: reader,
            allowedDevices: allowedDevices, exclusions: exclusions,
            hardLinks: hardLinks, metrics: metrics, isCancelled: isCancelled
        )
        guard retried, !isCancelled(),
              refreshLargeFileSizes(in: tree, isCancelled: isCancelled) else { return false }
        metrics.completeStep()
        tree.withLock { current in
            current.normalizeHardLinks()
            current.compactIfFragmented()
        }
        return true
    }

    private static func readDirectories(
        _ paths: [String],
        allowedDevices: Set<dev_t>,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> [DirectoryReadResult?] {
        let workers = min(TraversalScanner.subtreeWorkerCount, paths.count)
        guard workers > 1 else { return Array(repeating: nil, count: paths.count) }
        let next = Mutex(0)
        let listings = Mutex([DirectoryReadResult?](repeating: nil, count: paths.count))
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<workers {
                group.addTask {
                    let reader = BulkDirectoryReader()
                    while !isCancelled() {
                        let index = next.withLock { value in
                            defer { value += 1 }
                            return value
                        }
                        guard index < paths.count else { return }
                        let listing = reader.read(
                            directoryAt: paths[index], allowedDevices: allowedDevices
                        )
                        listings.withLock { $0[index] = listing }
                    }
                }
            }
        }
        return listings.withLock { $0 }
    }

    private static func retryUnreadableDirectories(
        in tree: borrowing Mutex<FileTree>,
        rootPath: String,
        reader: BulkDirectoryReader,
        allowedDevices: Set<dev_t>,
        exclusions: ScanExclusions,
        hardLinks: HardLinkPolicy,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let paths = tree.withLock { current in
            current.unreadableDirectories.map { current.path(of: $0) }
        }
        for path in paths {
            if isCancelled() { return false }
            guard case .contents = reader.read(
                directoryAt: path, allowedDevices: allowedDevices
            ) else { continue }
            let consistent = await rescanSubtree(
                at: path, rootPath: rootPath,
                tree: tree, allowedDevices: allowedDevices,
                exclusions: exclusions, hardLinks: hardLinks,
                metrics: metrics, isCancelled: isCancelled
            )
            guard consistent else { return false }
        }
        return true
    }

    private static let driftCheckMinimumBytes: Int64 = 64 << 20

    private static func refreshLargeFileSizes(
        in tree: borrowing Mutex<FileTree>,
        isCancelled: @Sendable () -> Bool
    ) -> Bool {
        let candidates = tree.withLock { current in
            current.reachableFiles(allocatedAtLeast: driftCheckMinimumBytes).map {
                (id: $0, path: current.path(of: $0))
            }
        }
        var updates: [(id: FileTree.NodeID, size: Int64)] = []
        for candidate in candidates {
            if isCancelled() { return false }
            var info = stat()
            guard lstat(candidate.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                continue
            }
            updates.append((candidate.id, Int64(info.st_blocks) * 512))
        }
        tree.withLock { current in
            for update in updates {
                current.updateAllocatedSize(of: update.id, to: update.size)
            }
        }
        return true
    }

    private static func resolveTarget(
        at path: String, rootPath: String, in tree: borrowing Mutex<FileTree>
    ) -> FileTree.NodeID? {
        guard path == rootPath || !VolumeAttributes.isVolumeRoot(path) else { return nil }
        return tree.withLock { current in
            guard let id = current.nodeID(forPath: path, rootPath: rootPath),
                  current.isDirectory(id) else { return nil }
            return id
        }
    }

    private static func updateDirectory(
        at path: String,
        rootPath: String,
        listing: DirectoryReadResult?,
        tree: borrowing Mutex<FileTree>,
        reader: BulkDirectoryReader,
        allowedDevices: Set<dev_t>,
        exclusions: ScanExclusions,
        hardLinks: HardLinkPolicy,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> Bool {
        guard let node = resolveTarget(at: path, rootPath: rootPath, in: tree) else { return true }

        let outcome = listing ?? reader.read(directoryAt: path, allowedDevices: allowedDevices)
        guard case .contents(var contents, let device) = outcome else {
            tree.withLock {
                $0.removeAllChildren(of: node)
                if case .unreadable = outcome { $0.setUnreadable(node, true) }
            }
            return true
        }
        contents.removeExcluded(inDirectory: path, using: exclusions)

        let prefix = path.directoryPrefix
        for file in contents.files where file.linkCount > 1 && file.fileID > 0 {
            let key = FileTree.HardLinkKey(device: device, fileID: file.fileID)
            guard hardLinks.allows(key, at: prefix + file.name) else { return false }
        }

        var newSubdirectories: [(name: String, id: FileTree.NodeID)] = []
        var updatedBytes: Int64 = 0

        tree.withLock { current in
            var survivingDirectories: [String: FileTree.NodeID] = [:]
            for child in current.children(of: node) where current.isDirectory(child) {
                survivingDirectories[current.name(of: child)] = child
            }
            current.removeAllChildren(of: node)
            current.setUnreadable(node, contents.isIncomplete)

            for file in contents.files {
                let id = current.addNode(
                    name: file.name, parent: node, size: file.size, isDirectory: false
                )
                if file.linkCount > 1, file.fileID > 0 {
                    current.recordHardLink(
                        id,
                        key: FileTree.HardLinkKey(device: device, fileID: file.fileID),
                        allocatedSize: file.size
                    )
                }
                updatedBytes += file.size
            }
            for entry in contents.subdirectories {
                if let existing = survivingDirectories[entry.name],
                   current.fileID(of: existing) == entry.fileID {
                    current.link(existing, under: node)
                } else {
                    let id = current.addNode(
                        name: entry.name, parent: node, size: 0,
                        isDirectory: true, fileID: entry.fileID
                    )
                    newSubdirectories.append((entry.name, id))
                }
            }
            for name in contents.mountPointNames {
                current.addNode(name: name, parent: node, size: 0, isDirectory: true)
            }
        }

        metrics.add(
            bytes: updatedBytes,
            items: contents.files.count + contents.subdirectories.count
        )

        for (name, id) in newSubdirectories {
            if isCancelled() { return true }
            let consistent = await adoptScannedSubtree(
                ofPath: prefix + name, under: id, tree: tree,
                allowedDevices: allowedDevices, exclusions: exclusions,
                hardLinks: hardLinks, metrics: metrics, isCancelled: isCancelled
            )
            guard consistent else { return false }
        }
        return true
    }

    private static func rescanSubtree(
        at path: String,
        rootPath: String,
        tree: borrowing Mutex<FileTree>,
        allowedDevices: Set<dev_t>,
        exclusions: ScanExclusions,
        hardLinks: HardLinkPolicy,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> Bool {
        guard let node = resolveTarget(at: path, rootPath: rootPath, in: tree) else { return true }
        tree.withLock { $0.removeAllChildren(of: node) }
        return await adoptScannedSubtree(
            ofPath: path, under: node, tree: tree,
            allowedDevices: allowedDevices, exclusions: exclusions,
            hardLinks: hardLinks, metrics: metrics, isCancelled: isCancelled
        )
    }

    private static func adoptScannedSubtree(
        ofPath path: String,
        under node: FileTree.NodeID,
        tree: borrowing Mutex<FileTree>,
        allowedDevices: Set<dev_t>,
        exclusions: ScanExclusions,
        hardLinks: HardLinkPolicy,
        metrics: ScanMetrics,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let scanned = await TraversalScanner.scan(
            path: path, rootName: path, allowedDevices: allowedDevices,
            exclusions: exclusions, metrics: metrics, isCancelled: isCancelled
        )
        for (id, key) in scanned.hardLinkedNodes {
            guard hardLinks.allows(key, at: scanned.path(of: id)) else { return false }
        }
        tree.withLock { current in
            current.setUnreadable(node, scanned.isUnreadable(FileTree.rootID))
            for child in scanned.children(of: FileTree.rootID) {
                current.adoptSubtree(from: scanned, otherNode: child, under: node)
            }
        }
        return true
    }

    private struct HardLinkPolicy {
        let known: Set<FileTree.HardLinkKey>
        let capturedAt: Date

        func allows(_ key: FileTree.HardLinkKey, at path: String) -> Bool {
            known.contains(key) || isCreated(afterCapture: path)
        }

        private func isCreated(afterCapture path: String) -> Bool {
            var info = stat()
            guard lstat(path, &info) == 0 else { return false }
            let birth = Double(info.st_birthtimespec.tv_sec)
                + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
            return birth > capturedAt.timeIntervalSince1970
        }
    }
}
