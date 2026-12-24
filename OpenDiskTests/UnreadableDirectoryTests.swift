import Foundation
import Testing
@testable import OpenDisk

@Suite("Folders that couldn't be read", .serialized)
struct UnreadableDirectoryTests {
    private let fileManager = FileManager.default

    private func withTemporaryTree(_ body: (URL) async throws -> Void) async throws {
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("UnreadableDirectoryTests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            for path in ["", "locked", "locked/inner"] {
                try? setAccess(true, to: root.appendingPathComponent(path))
            }
            try? fileManager.removeItem(at: root)
        }
        try await body(root)
    }

    private func setAccess(_ allowed: Bool, to url: URL) throws {
        try fileManager.setAttributes([.posixPermissions: allowed ? 0o755 : 0o000], ofItemAtPath: url.path)
    }

    private func write(_ url: URL, bytes: Int) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: url)
    }

    private func scan(_ root: URL) async -> FileTree {
        await TraversalScanner.scan(
            path: root.path, rootName: root.path, metrics: ScanMetrics(), isCancelled: { false }
        )
    }

    private func update(_ tree: FileTree, root: URL, changed: [URL] = []) async throws -> FileTree {
        let device = try #require(VolumeAttributes.deviceID(ofPath: root.path))
        let live = Mutex(tree)
        let applied = await IncrementalUpdater.apply(
            FSEventsChangeJournal.Changes(changedDirectories: changed.map(\.path)),
            to: live, rootPath: root.path, allowedDevices: [device],
            newInodesSince: .distantFuture, metrics: ScanMetrics(), isCancelled: { false }
        )
        #expect(applied)
        return live.withLock { $0 }
    }

    private func unreadablePaths(_ tree: FileTree) -> [String] {
        tree.unreadableDirectories.map { tree.path(of: $0) }.sorted()
    }

    private func total(_ tree: FileTree) -> Int64 {
        var rolled = tree
        rolled.rollUpDirectorySizes()
        return rolled.size(of: FileTree.rootID)
    }

    @Test("a folder that becomes readable is scanned, even though nothing on disk changed")
    func grantedFolderIsScanned() async throws {
        try await withTemporaryTree { root in
            let locked = root.appendingPathComponent("locked", isDirectory: true)
            try write(locked.appendingPathComponent("deep/big.bin"), bytes: 200_000)
            try write(root.appendingPathComponent("open.bin"), bytes: 5_000)
            try setAccess(false, to: locked)
            let before = await scan(root)
            #expect(unreadablePaths(before) == [locked.path])

            try setAccess(true, to: locked)
            let after = try await update(before, root: root)

            #expect(unreadablePaths(after).isEmpty)
            let rescanned = await scan(root)
            #expect(total(after) == total(rescanned))
            #expect(total(after) >= 205_000)
        }
    }

    @Test("a folder that still can't be read stays on the list")
    func deniedFolderIsRemembered() async throws {
        try await withTemporaryTree { root in
            let locked = root.appendingPathComponent("locked", isDirectory: true)
            try write(locked.appendingPathComponent("a.bin"), bytes: 5_000)
            try setAccess(false, to: locked)

            let updated = try await update(await scan(root), root: root, changed: [root])

            #expect(unreadablePaths(updated) == [locked.path])
        }
    }

    @Test("a locked folder inside a newly readable one is listed in its place")
    func nestedLockedFolder() async throws {
        try await withTemporaryTree { root in
            let locked = root.appendingPathComponent("locked", isDirectory: true)
            let inner = locked.appendingPathComponent("inner", isDirectory: true)
            try write(inner.appendingPathComponent("a.bin"), bytes: 5_000)
            try setAccess(false, to: inner)
            try setAccess(false, to: locked)
            let before = await scan(root)

            try setAccess(true, to: locked)
            let halfOpen = try await update(before, root: root)
            #expect(unreadablePaths(halfOpen) == [inner.path])

            try setAccess(true, to: inner)
            let open = try await update(halfOpen, root: root)
            #expect(unreadablePaths(open).isEmpty)
            let rescanned = await scan(root)
            #expect(total(open) == total(rescanned))
        }
    }

    @Test("a folder that loses access between scans is retried later")
    func revokedThenGranted() async throws {
        try await withTemporaryTree { root in
            let locked = root.appendingPathComponent("locked", isDirectory: true)
            try write(locked.appendingPathComponent("a.bin"), bytes: 50_000)
            let before = await scan(root)

            try setAccess(false, to: locked)
            let denied = try await update(before, root: root, changed: [locked])
            #expect(unreadablePaths(denied) == [locked.path])

            try setAccess(true, to: locked)
            let granted = try await update(denied, root: root)
            #expect(unreadablePaths(granted).isEmpty)
            #expect(total(granted) == total(before))
        }
    }

    @Test("a deleted folder is no longer listed")
    func deletedFolderIsForgotten() async throws {
        try await withTemporaryTree { root in
            let locked = root.appendingPathComponent("locked", isDirectory: true)
            try fileManager.createDirectory(at: locked, withIntermediateDirectories: true)
            try setAccess(false, to: locked)
            let before = await scan(root)

            #expect(rmdir(locked.path) == 0)
            let updated = try await update(before, root: root, changed: [root])

            #expect(unreadablePaths(updated).isEmpty)
        }
    }

    @Test("the list survives compaction, saving and merging")
    func markersFollowTheirFolders() throws {
        var tree = FileTree(rootName: "/r")
        let gone = tree.addNode(name: "gone", parent: FileTree.rootID, size: 0, isDirectory: true)
        let kept = tree.addNode(name: "kept", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.setUnreadable(gone, true)
        tree.setUnreadable(kept, true)
        tree.removeChild(named: "gone", of: FileTree.rootID)

        let compacted = tree.compactIfFragmented(minimumFraction: 0)
        #expect(compacted)
        #expect(unreadablePaths(tree) == ["/r/kept"])

        let decoded = try #require(FileTree(serializedData: tree.serializedData()))
        #expect(unreadablePaths(decoded) == ["/r/kept"])

        var merged = FileTree(rootName: "/")
        let volume = merged.addNode(name: "volume", parent: FileTree.rootID, size: 0, isDirectory: true)
        merged.merge(decoded, into: volume)
        #expect(unreadablePaths(merged) == ["/volume/kept"])
    }

    @Test("rescanning a location after access is granted shows its contents")
    func rescanAfterGrantingAccess() async throws {
        try await withTemporaryTree { root in
            try write(root.appendingPathComponent("a.bin"), bytes: 50_000)
            try setAccess(false, to: root)
            defer {
                if let cache = ScanCache.cacheFileURL(forRoot: root.path, exclusions: .stored()) {
                    try? fileManager.removeItem(at: cache)
                }
            }
            let engine = ScanEngine()
            let denied = await engine.scan(path: root.path) { _ in }
            #expect(denied.unreadableDirectories == 1)
            try await waitForCache(of: root)

            let stillDenied = await engine.scan(path: root.path) { _ in }
            #expect(stillDenied.unreadableDirectories == 1)

            try setAccess(true, to: root)
            let granted = await engine.scan(path: root.path) { _ in }
            #expect(granted.unreadableDirectories == 0)
            #expect(granted.tree.size(of: FileTree.rootID) >= 50_000)
        }
    }

    private func waitForCache(of root: URL) async throws {
        for _ in 0..<100 where ScanCache.peek(forRoot: root.path, exclusions: .stored()) == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(ScanCache.peek(forRoot: root.path, exclusions: .stored()) != nil)
    }
}
