import Darwin
import Foundation
import Testing
@testable import OpenDisk

@Suite("Directory file IDs in FileTree")
struct DirectoryFileIDTests {
    private func sampleTree() -> FileTree {
        var tree = FileTree(rootName: "/Volumes/T", rootFileID: 2)
        let first = tree.addNode(name: "first", parent: FileTree.rootID, size: 0, isDirectory: true, fileID: 10)
        tree.addNode(name: "a.bin", parent: first, size: 5, isDirectory: false)
        tree.addNode(name: "unknown", parent: FileTree.rootID, size: 0, isDirectory: true)
        let second = tree.addNode(name: "second", parent: FileTree.rootID, size: 0, isDirectory: true, fileID: 30)
        tree.addNode(name: "nested", parent: second, size: 0, isDirectory: true, fileID: 40)
        return tree
    }

    private func fileIDs(_ tree: FileTree) -> [String: UInt64] {
        var result: [String: UInt64] = [:]
        var stack: [FileTree.NodeID] = [FileTree.rootID]
        while let id = stack.popLast() {
            if tree.isDirectory(id) { result[tree.path(of: id)] = tree.fileID(of: id) }
            stack.append(contentsOf: tree.children(of: id))
        }
        return result
    }

    private let expected: [String: UInt64] = [
        "/Volumes/T": 2, "/Volumes/T/first": 10, "/Volumes/T/unknown": 0,
        "/Volumes/T/second": 30, "/Volumes/T/second/nested": 40,
    ]

    @Test("each directory reports its own ID, and 0 when none was recorded")
    func lookup() {
        #expect(fileIDs(sampleTree()) == expected)
    }

    @Test("IDs survive a cache round trip")
    func roundTrip() throws {
        let decoded = try #require(FileTree(serializedData: sampleTree().serializedData()))
        #expect(fileIDs(decoded) == expected)
    }

    @Test("a cache cut off inside the IDs is rejected")
    func truncatedCache() {
        #expect(FileTree(serializedData: sampleTree().serializedData().dropLast(4)) == nil)
    }

    @Test("IDs follow their directories through compaction")
    func compaction() {
        var tree = sampleTree()
        tree.removeChild(named: "first", of: FileTree.rootID)
        let compacted = tree.compactIfFragmented(minimumFraction: 0)
        #expect(compacted)
        var remaining = expected
        remaining["/Volumes/T/first"] = nil
        #expect(fileIDs(tree) == remaining)
    }

    @Test("IDs are copied when another tree is adopted")
    func adoption() throws {
        let source = sampleTree()
        var tree = FileTree(rootName: "/Volumes/T", rootFileID: 2)
        for child in source.children(of: FileTree.rootID) {
            tree.adoptSubtree(from: source, otherNode: child, under: FileTree.rootID)
        }
        #expect(fileIDs(tree) == expected)
    }
}

@Suite("Replaced folders in incremental updates", .serialized)
struct ReplacedDirectoryTests {
    private let fileManager = FileManager.default

    private func withTemporaryTree(_ body: (URL) async throws -> Void) async throws {
        let base = fileManager.temporaryDirectory
            .appendingPathComponent("ReplacedDirectoryTests-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("root", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: base) }
        try await body(root)
    }

    private func write(_ url: URL, bytes: Int) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: url)
    }

    private func move(_ source: URL, to destination: URL, flags: Int32 = 0) throws {
        try #require(renamex_np(source.path, destination.path, UInt32(flags)) == 0)
    }

    private func scan(_ root: URL) async -> FileTree {
        await TraversalScanner.scan(
            path: root.path, rootName: root.path,
            metrics: ScanMetrics(), isCancelled: { false }
        )
    }

    private func update(
        _ tree: FileTree, root: URL, changed: [URL]
    ) async throws -> (applied: Bool, tree: FileTree) {
        let device = try #require(VolumeAttributes.deviceID(ofPath: root.path))
        let live = Mutex(tree)
        let applied = await IncrementalUpdater.apply(
            FSEventsChangeJournal.Changes(changedDirectories: changed.map(\.path)),
            to: live, rootPath: root.path, allowedDevices: [device],
            newInodesSince: .distantFuture,
            metrics: ScanMetrics(), isCancelled: { false }
        )
        return (applied, live.withLock { $0 })
    }

    private func listing(_ tree: FileTree) -> [String: Int64] {
        var rolled = tree
        rolled.rollUpDirectorySizes()
        var result: [String: Int64] = [:]
        var stack: [FileTree.NodeID] = [FileTree.rootID]
        while let id = stack.popLast() {
            result[rolled.path(of: id)] = rolled.size(of: id)
            stack.append(contentsOf: rolled.children(of: id))
        }
        return result
    }

    @Test("a folder moved over an old one shows its own contents")
    func movedIntoPlace() async throws {
        try await withTemporaryTree { root in
            let app = root.appendingPathComponent("App.app", isDirectory: true)
            let outside = root.deletingLastPathComponent()
            let update = outside.appendingPathComponent("Update.app", isDirectory: true)
            try write(app.appendingPathComponent("Contents/old.bin"), bytes: 20_000)
            try write(update.appendingPathComponent("Contents/new.bin"), bytes: 400_000)
            let before = await scan(root)

            try move(app, to: outside.appendingPathComponent("Old.app"))
            try move(update, to: app)
            let (applied, after) = try await self.update(before, root: root, changed: [root])

            #expect(applied)
            #expect(listing(after) == listing(await scan(root)))
            #expect(listing(after)[app.path + "/Contents/new.bin"] != nil)
        }
    }

    @Test("two folders that trade names trade contents")
    func swappedNames() async throws {
        try await withTemporaryTree { root in
            let current = root.appendingPathComponent("builds/current", isDirectory: true)
            let next = root.appendingPathComponent("builds/next", isDirectory: true)
            try write(current.appendingPathComponent("lib/a.bin"), bytes: 20_000)
            try write(next.appendingPathComponent("lib/a.bin"), bytes: 400_000)
            let before = await scan(root)

            try move(next, to: current, flags: Int32(RENAME_SWAP))
            let (applied, after) = try await update(
                before, root: root, changed: [root.appendingPathComponent("builds")]
            )

            #expect(applied)
            #expect(listing(after) == listing(await scan(root)))
        }
    }

    @Test("a replaced folder is right in the saved scan too")
    func replacementAfterCacheRoundTrip() async throws {
        try await withTemporaryTree { root in
            let folder = root.appendingPathComponent("folder", isDirectory: true)
            let other = root.appendingPathComponent("other", isDirectory: true)
            try write(folder.appendingPathComponent("a.bin"), bytes: 20_000)
            try write(other.appendingPathComponent("b.bin"), bytes: 400_000)
            let saved = try #require(FileTree(serializedData: await scan(root).serializedData()))

            try fileManager.removeItem(at: folder)
            try move(other, to: folder)
            let (_, first) = try await update(saved, root: root, changed: [root])
            let resaved = try #require(FileTree(serializedData: first.serializedData()))
            let (applied, second) = try await update(resaved, root: root, changed: [root])

            #expect(applied)
            #expect(listing(second) == listing(await scan(root)))
        }
    }

    @Test("folders that were not replaced are kept without being read again")
    func untouchedFoldersAreKept() async throws {
        try await withTemporaryTree { root in
            let kept = root.appendingPathComponent("kept", isDirectory: true)
            try write(kept.appendingPathComponent("a.bin"), bytes: 20_000)
            let before = await scan(root)

            try write(kept.appendingPathComponent("unreported.bin"), bytes: 20_000)
            try write(root.appendingPathComponent("new.bin"), bytes: 5_000)
            let (applied, after) = try await update(before, root: root, changed: [root])

            #expect(applied)
            #expect(after.nodeID(atComponents: ["new.bin"]) != nil)
            #expect(after.nodeID(atComponents: ["kept", "a.bin"]) != nil)
            #expect(after.nodeID(atComponents: ["kept", "unreported.bin"]) == nil)
        }
    }

    @Test("replacing the scanned folder itself asks for a full scan")
    func replacedRoot() async throws {
        try await withTemporaryTree { root in
            let outside = root.deletingLastPathComponent()
            let other = outside.appendingPathComponent("other", isDirectory: true)
            try write(root.appendingPathComponent("a.bin"), bytes: 20_000)
            try write(other.appendingPathComponent("b.bin"), bytes: 400_000)
            let before = await scan(root)

            try move(other, to: root, flags: Int32(RENAME_SWAP))
            let (applied, _) = try await update(before, root: root, changed: [])

            #expect(!applied)
        }
    }
}
