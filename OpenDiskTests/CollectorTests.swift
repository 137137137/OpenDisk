import Foundation
import Testing
@testable import OpenDisk

@MainActor
@Suite("Collector", .serialized)
struct CollectorTests {
    private func makeTempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CollectorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeFile(_ name: String, in dir: URL, bytes: Int = 4) throws -> CollectedFile {
        let url = dir.appendingPathComponent(name)
        try Data(count: bytes).write(to: url)
        return CollectedFile(path: url.path, name: name, size: Int64(bytes), isDirectory: false)
    }

    private func makeDir(_ name: String, in dir: URL, size: Int64 = 0) throws -> CollectedFile {
        let url = dir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return CollectedFile(path: url.path, name: name, size: size, isDirectory: true)
    }

    @Test("collecting a folder swallows its already-collected children")
    func parentSwallowsChild() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try makeDir("dir", in: root, size: 10)
        let child = try makeFile("child.bin", in: dir.url, bytes: 4)

        let collector = Collector()
        collector.add(child)
        collector.add(dir)

        #expect(collector.count == 1)
        #expect(collector.contains(path: dir.path))
        #expect(!collector.contains(path: child.path))
        #expect(collector.totalBytes == 10)
    }

    @Test("adding a child under a collected folder is a no-op")
    func childUnderCollectedParentIgnored() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try makeDir("dir", in: root, size: 10)
        let child = try makeFile("child.bin", in: dir.url, bytes: 4)

        let collector = Collector()
        collector.add(dir)
        collector.add(child)

        #expect(collector.count == 1)
        #expect(collector.contains(path: dir.path))
        #expect(collector.totalBytes == 10)
        collector.undo()
        #expect(collector.isEmpty)
        #expect(!collector.canUndo)
    }

    @Test("duplicate adds are ignored and record no undo step")
    func duplicatesIgnored() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try makeFile("a.bin", in: root, bytes: 4)

        let collector = Collector()
        collector.add(file)
        collector.add(file)

        #expect(collector.count == 1)
        #expect(collector.totalBytes == 4)
        collector.undo()
        #expect(collector.isEmpty)
        #expect(!collector.canUndo)
    }

    @Test("totals track additions and removals")
    func totalsTrackChanges() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)
        let b = try makeFile("b.bin", in: root, bytes: 8)

        let collector = Collector()
        #expect(collector.isEmpty)
        #expect(collector.totalBytes == 0)

        collector.add([a, b])
        #expect(collector.count == 2)
        #expect(collector.totalBytes == 12)

        collector.remove(a)
        #expect(collector.count == 1)
        #expect(collector.totalBytes == 8)
        #expect(!collector.contains(path: a.path))
        #expect(collector.contains(path: b.path))

        collector.clear()
        #expect(collector.isEmpty)
        #expect(collector.totalBytes == 0)
    }

    @Test("undo restores the collection one change at a time")
    func undoStepsBack() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)
        let b = try makeFile("b.bin", in: root, bytes: 8)

        let collector = Collector()
        collector.add(a)
        collector.add(b)
        #expect(collector.count == 2)

        collector.undo()
        #expect(collector.count == 1)
        #expect(collector.contains(path: a.path))
        #expect(!collector.contains(path: b.path))

        collector.undo()
        #expect(collector.isEmpty)
        #expect(!collector.canUndo)

        collector.undo()
        #expect(collector.isEmpty)
    }

    @Test("a batch add undoes as a single step")
    func batchAddUndoesAtOnce() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)
        let b = try makeFile("b.bin", in: root, bytes: 8)

        let collector = Collector()
        collector.add([a, b])
        #expect(collector.count == 2)
        collector.undo()
        #expect(collector.isEmpty)
        #expect(!collector.canUndo)
    }

    @Test("a multi-selection keeps every item, including broken symlinks")
    func multiSelectionAddsEveryItem() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)
        let folder = try makeDir("folder", in: root, size: 16)
        let link = root.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(
            atPath: link.path, withDestinationPath: root.appendingPathComponent("gone").path
        )
        let dangling = CollectedFile(path: link.path, name: "dangling", size: 0, isDirectory: false)

        let collector = Collector()
        collector.add([a, folder, dangling])

        #expect(collector.count == 3)
        #expect(collector.contains(path: a.path))
        #expect(collector.contains(path: folder.path))
        #expect(collector.contains(path: dangling.path))
    }

    @Test("removals and clears can be undone")
    func removeAndClearUndo() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)

        let collector = Collector()
        collector.add(a)
        collector.remove(a)
        #expect(collector.isEmpty)
        collector.undo()
        #expect(collector.contains(path: a.path))

        collector.clear()
        #expect(collector.isEmpty)
        collector.undo()
        #expect(collector.count == 1)
    }

    @Test("protected paths are refused and surface a notice")
    func protectedPathRefused() throws {
        let collector = Collector()
        collector.add(CollectedFile(path: "/System", name: "System", size: 1, isDirectory: true))

        #expect(collector.isEmpty)
        #expect(collector.blockedNotice?.contains("System") == true)
        #expect(!collector.canUndo)
    }

    @Test("synthetic and nonexistent paths are refused silently")
    func syntheticAndMissingRefused() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("never-created.bin")

        let collector = Collector()
        collector.add(CollectedFile(path: "::synthetic", name: "synthetic", size: 1, isDirectory: false))
        collector.add(CollectedFile(path: missing.path, name: "never-created.bin", size: 1, isDirectory: false))

        #expect(collector.isEmpty)
        #expect(collector.blockedNotice == nil)
        #expect(!collector.canUndo)
    }

    @Test("contains(path:) matches exactly the collected paths")
    func containsPath() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)

        let collector = Collector()
        #expect(!collector.contains(path: a.path))
        collector.add(a)
        #expect(collector.contains(path: a.path))
        #expect(!collector.contains(path: root.path))
    }

    @Test("deleteAll removes temp files, reports totals, and clears undo")
    func deleteAllRemovesTempFiles() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)
        let dir = try makeDir("dir", in: root, size: 8)
        _ = try makeFile("inner.bin", in: dir.url, bytes: 8)

        let collector = Collector()
        collector.add([a, dir])
        #expect(collector.count == 2)

        let result = await collector.deleteAll()

        #expect(result.deletedCount == 2)
        #expect(result.failures.isEmpty)
        #expect(result.freedBytes == 12)
        #expect(!FileManager.default.fileExists(atPath: a.path))
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(collector.isEmpty)
        #expect(collector.deletionProgress == nil)
        #expect(!collector.canUndo)
    }

    @Test("deleteAll keeps failed items and reports the failure")
    func deleteAllReportsFailures() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)
        let doomed = try makeFile("gone.bin", in: root, bytes: 8)

        let collector = Collector()
        collector.add([a, doomed])
        try FileManager.default.removeItem(at: doomed.url)

        let result = await collector.deleteAll()

        #expect(result.deletedCount == 1)
        #expect(result.failures.count == 1)
        #expect(result.failures.first?.path == doomed.path)
        #expect(result.freedBytes == 4)
        #expect(collector.count == 1)
        #expect(collector.contains(path: doomed.path))
        #expect(!collector.contains(path: a.path))
    }

    @Test("deleteAll(.trash) hands every item to the trasher and keeps nothing behind")
    func deleteAllMovesToTrash() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let a = try makeFile("a.bin", in: root, bytes: 4)
        let dir = try makeDir("dir", in: root, size: 8)
        _ = try makeFile("inner.bin", in: dir.url, bytes: 8)

        let collector = Collector(trasher: { url in
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        })
        collector.add([a, dir])

        let result = await collector.deleteAll(.trash)

        #expect(result.disposal == .trash)
        #expect(result.deletedCount == 2)
        #expect(result.failures.isEmpty)
        #expect(result.freedBytes == 12)
        #expect(!FileManager.default.fileExists(atPath: a.path))
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("a.bin").path))
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("dir/inner.bin").path))
        #expect(collector.isEmpty)
        #expect(collector.deletionProgress == nil)
        #expect(!collector.canUndo)
    }

    @Test("deleteAll(.trash) keeps items the trasher refuses and reports why")
    func deleteAllTrashReportsFailures() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let kept = try makeFile("kept.bin", in: root, bytes: 4)
        let refused = try makeFile("refused.bin", in: root, bytes: 8)

        let collector = Collector(trasher: { url in
            if url.lastPathComponent == "refused.bin" {
                throw CocoaError(.featureUnsupported)
            }
            try FileManager.default.removeItem(at: url)
        })
        collector.add([kept, refused])

        let result = await collector.deleteAll(.trash)

        #expect(result.deletedCount == 1)
        #expect(result.freedBytes == 4)
        #expect(result.failures.map(\.path) == [refused.path])
        #expect(FileManager.default.fileExists(atPath: refused.path))
        #expect(collector.count == 1)
        #expect(collector.contains(path: refused.path))
    }

    @Test("deleteAll defaults to permanent deletion and never calls the trasher")
    func deleteAllDefaultSkipsTrasher() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)

        let collector = Collector(trasher: { _ in Issue.record("trasher should not run for .delete") })
        collector.add(a)

        let result = await collector.deleteAll()

        #expect(result.disposal == .delete)
        #expect(result.deletedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: a.path))
    }

    @Test("dropping a dragged-out item where nothing accepts it removes it from the collector")
    func dragOutToNowhereRemoves() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.txt", in: root)
        let b = try makeFile("b.txt", in: root)
        let collector = Collector()
        collector.add([a, b])

        collector.beginDragOut([a])
        collector.endDragOut(operation: [])

        #expect(collector.items == [b])
        #expect(collector.draggingOut == nil)
        #expect(FileManager.default.fileExists(atPath: a.path))
        collector.undo()
        #expect(collector.items == [a, b])
    }

    @Test("dropping back on the collector keeps the item, elsewhere in the window removes it")
    func dragOutRespectsKeepZones() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.txt", in: root)
        let b = try makeFile("b.txt", in: root)
        let collector = Collector()
        collector.add([a, b])
        collector.keepZones["footer"] = CGRect(x: 0, y: 400, width: 400, height: 60)

        collector.beginDragOut([a])
        collector.endDragOut(operation: .copy)
        collector.resolveDragOut(droppedAt: CGPoint(x: 100, y: 420))
        #expect(collector.items == [a, b])
        #expect(collector.draggingOut == nil)

        collector.beginDragOut([a])
        collector.resolveDragOut(droppedAt: CGPoint(x: 100, y: 100))
        collector.endDragOut(operation: .copy)
        #expect(collector.items == [b])
    }

    @Test("dragging out everything clears the collector and the files stay on disk")
    func dragOutAll() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try ["a", "b", "c"].map { try makeFile("\($0).txt", in: root) }
        let collector = Collector()
        collector.add(files)

        collector.beginDragOut(collector.items)
        collector.endDragOut(operation: [])

        #expect(collector.isEmpty)
        let allExist = files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        #expect(allExist)
    }

    @Test("typed session requests survive FolderItem conversion")
    func sessionRequestSurvivesFolderItemConversion() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try makeFile("sessions.db", in: root)
        let request = SessionPruneRequest(harness: .kimi, homeDirectory: root)
        let row = FolderItem(
            name: "Kimi Code — 3 archived sessions", path: database.path,
            size: 42, isDirectory: false, itemCount: 3, sessionPrune: request
        )

        let collected = CollectedFile(row)
        let collector = Collector()
        collector.add(collected)

        #expect(collected.sessionPrune == request)
        #expect(collector.includesSessionPrune)
    }

    @Test("session cleanup uses the typed pruner and never unlinks the database")
    func sessionCleanupUsesTypedPruner() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try makeFile("sessions.db", in: root)
        let request = SessionPruneRequest(harness: .kimi, homeDirectory: root)
        let requests = Mutex<[SessionPruneRequest]>([])
        let collector = Collector(sessionPruner: { request, _ in
            requests.withLock { $0.append(request) }
            return SessionPruneResult(attempted: 3, deleted: 3, failed: [], remaining: 0)
        })
        collector.add(CollectedFile(
            path: database.path, name: database.name, size: 42,
            isDirectory: false, sessionPrune: request
        ))

        let result = await collector.deleteAll()

        #expect(requests.withLock { $0 } == [request])
        #expect(result.deletedCount == 1)
        #expect(result.freedBytes == 42)
        #expect(collector.isEmpty)
        #expect(FileManager.default.fileExists(atPath: database.path))
    }

    @Test("failed session cleanup retains the row and the database")
    func failedSessionCleanupRetainsRow() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try makeFile("sessions.db", in: root)
        let request = SessionPruneRequest(harness: .kimi, homeDirectory: root)
        let collector = Collector(sessionPruner: { _, _ in
            SessionPruneResult(
                attempted: 1, deleted: 0,
                failed: [SessionPruneFailure(sessionID: "old", error: "changed")], remaining: 1
            )
        })
        collector.add(CollectedFile(
            path: database.path, name: database.name, size: 42,
            isDirectory: false, sessionPrune: request
        ))

        let result = await collector.deleteAll()

        #expect(result.deletedCount == 0)
        #expect(result.failures.first?.error == "changed")
        #expect(collector.contains(path: database.path))
        #expect(FileManager.default.fileExists(atPath: database.path))
    }
}
