import Foundation
import OSLog

struct DirectoryListing: Sendable {
    var items: [FolderItem]
    let caches: [CollectedFile]
    let total: Int64

    /// Builds size-ordered rows from a scan snapshot.
    ///
    /// Partial listings show folders whose sizes are still unknown unless their names
    /// start with a dot. The total includes entries too small to appear as rows.
    static func build(result: ScanResult, node: FileTree.NodeID, partial: Bool) throws -> DirectoryListing {
        let tree = result.tree
        let path = tree.path(of: node).directoryPrefix
        let sorted = try tree.sortedChildrenForDisplay(of: node) { child in
            tree.size(of: child) > 1024 ||
                (partial && tree.isDirectory(child) && !tree.name(of: child).hasPrefix("."))
        }
        var items = [FolderItem]()
        items.reserveCapacity(sorted.count + 1)
        for (offset, child) in sorted.enumerated() {
            if offset.isMultiple(of: 1024) { try Task.checkCancellation() }
            let name = tree.name(of: child)
            items.append(FolderItem(
                name: name, path: path + name, size: tree.size(of: child),
                isDirectory: tree.isDirectory(child), itemCount: tree.childCount(of: child)
            ))
        }
        let caches = node == FileTree.rootID ? cacheEntries(in: result) : []
        placePurgeable(caches: caches, system: 0, in: &items)
        if node == FileTree.rootID, !partial, !items.isEmpty {
            placeDuplicates(nil, in: &items)
        }
        return DirectoryListing(items: items, caches: caches, total: tree.size(of: node))
    }

    static func placePurgeable(caches: [CollectedFile], system: Int64, in items: inout [FolderItem]) {
        items.removeAll { $0.location == .purgeableSpace }
        guard !caches.isEmpty || system > 0 else { return }
        let bytes = caches.reduce(system) { $0 + $1.size }
        var row = FolderItem(
            name: StorageLocation.purgeableSpace.displayName, path: StorageLocation.purgeableSpace.id,
            size: bytes, isDirectory: true, itemCount: caches.count + (system > 0 ? 1 : 0)
        )
        row.sizeIsEstimate = system > 0
        items.insert(row, at: items.firstIndex { $0.sizeIsKnown && $0.size <= bytes } ?? items.endIndex)
    }

    static func placeHidden(_ entries: [FolderItem], in items: inout [FolderItem]) {
        items.removeAll { $0.location == .hiddenSpace }
        let bytes = entries.reduce(0) { $0 + $1.size }
        guard bytes > 0 else { return }
        var row = FolderItem(
            name: StorageLocation.hiddenSpace.displayName, path: StorageLocation.hiddenSpace.id,
            size: bytes, isDirectory: true, itemCount: entries.count
        )
        row.sizeIsEstimate = true
        items.insert(row, at: items.firstIndex { $0.sizeIsKnown && $0.size <= bytes } ?? items.endIndex)
    }

    static func placeDuplicates(_ total: DuplicateTotal?, in items: inout [FolderItem]) {
        items.removeAll { $0.location == .duplicateFiles }
        var row = FolderItem(
            name: StorageLocation.duplicateFiles.displayName, path: StorageLocation.duplicateFiles.id,
            size: total?.bytes ?? 0, isDirectory: true, itemCount: 0, sizeIsKnown: total != nil
        )
        row.sizeIsEstimate = total?.isEstimate ?? false
        let index = total.map { total in items.firstIndex { $0.size <= total.bytes } }
            ?? items.firstIndex { $0.location == .purgeableSpace }.map { $0 + 1 }
        items.insert(row, at: index ?? items.endIndex)
    }

    private static func cacheEntries(in result: ScanResult) -> [CollectedFile] {
        CleanableCacheCatalog.locations.compactMap { location in
            guard let node = result.tree.nodeID(forPath: location.path, rootPath: result.rootPath),
                  result.tree.isDirectory(node) else { return nil }
            let size = result.tree.size(of: node)
            guard size > 0 else { return nil }
            return CollectedFile(path: location.path, name: location.name, size: size, isDirectory: true)
        }
    }

    /// Previews the root's immediate children while waiting for the first scan snapshot.
    ///
    /// Folder sizes are unknown. The total includes only the listed files' allocated
    /// bytes. Cancellation or an enumeration failure returns `nil`.
    static func skeleton(forRoot path: String) async -> DirectoryListing? {
        let cancellation = CancellationFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let listing = try readSkeleton(path, cancellation: cancellation)
                        continuation.resume(returning: listing)
                    } catch is CancellationError {
                        continuation.resume(returning: nil)
                    } catch {
                        Diagnostics.scanning.debug("Initial directory listing failed for \(path, privacy: .private), code \((error as NSError).code)")
                        continuation.resume(returning: nil)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static func readSkeleton(_ path: String, cancellation: CancellationFlag) throws -> DirectoryListing {
        try cancellation.checkCancellation()
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .totalFileAllocatedSizeKey,
            .isSymbolicLinkKey, .isHiddenKey,
        ]
        let urls = try FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: path, isDirectory: true),
            includingPropertiesForKeys: Array(keys)
        )

        let prefix = path.directoryPrefix
        let exclusions = ScanExclusions.stored().matcher(forDirectory: path)
        var directories: [FolderItem] = []
        var files: [FolderItem] = []
        var total: Int64 = 0
        for url in urls {
            try cancellation.checkCancellation()
            let values = try? url.resourceValues(forKeys: keys)
            if values?.isSymbolicLink == true || values?.isHidden == true { continue }
            let isDirectory = values?.isDirectory ?? false
            let name = url.lastPathComponent
            if exclusions.excludes(name) { continue }
            let item = FolderItem(
                name: name,
                path: prefix + name,
                size: isDirectory ? 0 : Int64(values?.totalFileAllocatedSize ?? 0),
                isDirectory: isDirectory,
                itemCount: 0,
                sizeIsKnown: !isDirectory
            )
            if isDirectory {
                directories.append(item)
            } else {
                files.append(item)
                total += item.size
            }
        }
        let folders = try directories.sortedCheckingCancellation(check: cancellation.checkCancellation) {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let sorted = try files.sortedCheckingCancellation(check: cancellation.checkCancellation) { $0.size > $1.size }
        return DirectoryListing(items: folders + sorted, caches: [], total: total)
    }
}
