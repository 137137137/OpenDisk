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

        let result = await collector.deleteAll(.delete)

        #expect(result.processedCount == 2)
        #expect(result.failures.isEmpty)
        #expect(result.processedBytes == 12)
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

        let result = await collector.deleteAll(.delete)

        #expect(result.processedCount == 1)
        #expect(result.failures.count == 1)
        #expect(result.failures.first?.path == doomed.path)
        #expect(result.processedBytes == 4)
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
        #expect(result.processedCount == 2)
        #expect(result.failures.isEmpty)
        #expect(result.processedBytes == 12)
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

        #expect(result.processedCount == 1)
        #expect(result.processedBytes == 4)
        #expect(result.failures.map(\.path) == [refused.path])
        #expect(FileManager.default.fileExists(atPath: refused.path))
        #expect(collector.count == 1)
        #expect(collector.contains(path: refused.path))
    }

    @Test("failure details survive unrelated additions and clear on removal or successful retry")
    func persistentFailureDetails() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try makeFile("Budget.xlsx", in: root)
        let second = try makeFile("Résumé.pdf", in: root)
        let extra = try makeFile("notes.md", in: root)
        let fail = Mutex(true)
        let collector = Collector(trasher: { _ in
            if fail.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
        })
        collector.add([first, second])
        let result = await collector.deleteAll(.trash)
        #expect(collector.failureMessages.count == 2)
        collector.add(extra)
        collector.remove(first)
        #expect(collector.failureMessages.count == 1)
        #expect(collector.failureMessages[second.path] == result.failures.last?.error)

        fail.withLock { $0 = false }
        let retry = await collector.deleteAll(.trash)
        #expect(retry.processedCount == 2)
        #expect(collector.failureMessages.isEmpty)
    }

    @Test("explicit permanent deletion never calls the trasher")
    func deleteAllPermanentSkipsTrasher() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.bin", in: root, bytes: 4)

        let collector = Collector(trasher: { _ in Issue.record("trasher should not run for .delete") })
        collector.add(a)

        let result = await collector.deleteAll(.delete)

        #expect(result.disposal == .delete)
        #expect(result.processedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: a.path))
    }

    @Test("dropping a dragged-out item where nothing accepts it removes it from the collector")
    func dragOutToNowhereRemoves() throws {
        let drag = CollectorDrag()
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.txt", in: root)
        let b = try makeFile("b.txt", in: root)
        let collector = Collector()
        collector.add([a, b])

        drag.beginDragOut([a], from: collector)
        drag.endDragOut(operation: [])

        #expect(collector.items == [b])
        #expect(drag.draggingOut == nil)
        #expect(FileManager.default.fileExists(atPath: a.path))
        collector.undo()
        #expect(collector.items == [a, b])
    }

    @Test("dropping back on the collector keeps the item, elsewhere in the window removes it")
    func dragOutRespectsKeepZones() throws {
        let drag = CollectorDrag()
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a.txt", in: root)
        let b = try makeFile("b.txt", in: root)
        let collector = Collector()
        collector.add([a, b])
        drag.keepZones["footer"] = CGRect(x: 0, y: 400, width: 400, height: 60)

        drag.beginDragOut([a], from: collector)
        drag.endDragOut(operation: .copy)
        drag.resolveDragOut(droppedAt: CGPoint(x: 100, y: 420))
        #expect(collector.items == [a, b])
        #expect(drag.draggingOut == nil)

        drag.beginDragOut([a], from: collector)
        drag.resolveDragOut(droppedAt: CGPoint(x: 100, y: 100))
        drag.endDragOut(operation: .copy)
        #expect(collector.items == [b])
    }

    @Test("dragging out everything clears the collector and the files stay on disk")
    func dragOutAll() throws {
        let drag = CollectorDrag()
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try ["a", "b", "c"].map { try makeFile("\($0).txt", in: root) }
        let collector = Collector()
        collector.add(files)

        drag.beginDragOut(collector.items, from: collector)
        drag.endDragOut(operation: [])

        #expect(collector.isEmpty)
        let allExist = files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        #expect(allExist)
    }

    @Test("both operations refuse a replacement at a collected path", arguments: [Collector.Disposal.trash, .delete])
    func refusesReplacement(_ method: Collector.Disposal) async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try makeFile("report", in: root)
        let refuse: FileDisposal.Operation = { _ in Issue.record("Replacement reached disposal") }
        let collector = Collector(trasher: refuse, remover: refuse)
        collector.add(original)
        collector.clear()
        try FileManager.default.moveItem(at: original.url, to: root.appendingPathComponent("previous"))
        let replacement = try makeFile(original.name, in: root)
        collector.undo()

        let result = await collector.deleteAll(method)

        #expect(result.failures.map(\.path) == [original.path])
        #expect(result.processedCount == 0)
        #expect(result.processedBytes == 0)
        #expect(collector.items == [original])
        #expect(collector.blockedNotice != nil)
        #expect(FileManager.default.fileExists(atPath: replacement.path))
    }

    @Test("a directory replaced with a symbolic link cannot redirect disposal")
    func directoryReplacedBySymlink() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeDir("folder", in: root)
        let other = try makeDir("other", in: root)
        let collector = Collector(remover: { _ in Issue.record("Replaced folder reached removal") })
        collector.add(folder)
        try FileManager.default.moveItem(at: folder.url, to: root.appendingPathComponent("original"))
        try FileManager.default.createSymbolicLink(at: folder.url, withDestinationURL: other.url)
        let result = await collector.deleteAll(.delete)
        #expect(result.failures.map(\.path) == [folder.path])
        #expect(collector.items == [folder])
        #expect(result.processedCount == 0)
    }

    @Test("an outdated confirmation cannot dispose of a changed selection")
    func changedSelectionAfterConfirmation() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a", in: root)
        let b = try makeFile("b", in: root)
        let collector = Collector(remover: { _ in Issue.record("Unexpected removal") })
        collector.add(a)
        let revision = collector.revision
        collector.add(b)
        let result = await collector.deleteAll(.delete, confirmedAt: revision)
        #expect(result == nil)
        #expect(collector.items == [a, b])
        #expect(collector.canUndo)
    }

    @Test("an in-place edit after collection prevents disposal", arguments: [Collector.Disposal.trash, .delete])
    func modifiedContents(_ method: Collector.Disposal) async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try makeFile("notes", in: root)
        let refused: FileDisposal.Operation = { _ in Issue.record("Edited item was processed") }
        let collector = Collector(trasher: refused, remover: refused)
        collector.add(file)
        let handle = try FileHandle(forWritingTo: file.url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([1]))
        try handle.close()
        let result = await collector.deleteAll(method)
        #expect(result.failures.map(\.path) == [file.path])
        #expect(collector.items == [file])
    }

    @Test("a pending batch owns its targets and unrelated additions survive")
    func mutationsDuringDisposal() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeDir("folder", in: root)
        let a = try makeFile("a", in: folder.url)
        let b = try makeFile("b", in: root)
        let c = try makeFile("c", in: root)
        let started = AsyncStream<Void>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        let processed = Mutex<[String]>([])
        let collector = Collector(trasher: { url in
            processed.withLock { $0.append(url.path) }
            if url.path == a.path {
                started.continuation.finish()
                guard gate.wait(timeout: .now() + 5) == .success else { throw CocoaError(.userCancelled) }
            } else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }, remover: { _ in Issue.record("Concurrent disposal ran") })
        collector.add(a)
        collector.add(b)
        let disposal = Task { await collector.deleteAll(.trash) }
        for await _ in started.stream {}
        #expect(collector.isDeleting)
        #expect(!collector.canUndo)
        collector.undo()
        collector.remove(b)
        collector.clear()
        collector.add(folder)
        collector.add(c)
        #expect(collector.items == [a, b, c])
        let concurrent = await collector.deleteAll(.delete)
        #expect(concurrent.processedCount == 0)
        gate.signal()
        let result = await disposal.value
        #expect(!collector.isDeleting)
        #expect(processed.withLock { $0 } == [a.path, b.path])
        #expect(result.trashedBytes == a.size)
        #expect(result.removedBytes == 0)
        #expect(result.failures.map(\.path) == [b.path])
        #expect(collector.items == [b, c])
    }

    @Test("permanent removal is injectable and accounts for only successful targets")
    func injectableRemoval() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("a", in: root)
        let b = try makeFile("b", in: root)
        let collector = Collector(remover: { url in
            if url.path == b.path { throw CocoaError(.fileWriteNoPermission) }
        })
        collector.add([a, b])
        let result = await collector.deleteAll(.delete)
        #expect(result.removedBytes == a.size)
        #expect(result.trashedBytes == 0)
        #expect(collector.items == [b])
        #expect(FileManager.default.fileExists(atPath: a.path))
    }

    @Test("bulk purgeable collection excludes the Trash and Xcode Archives")
    func recoverableFilesAreNotCaches() {
        #expect(!CleanableCacheCatalog.locations.contains { $0.path.hasSuffix("/.Trash") })
        #expect(!CleanableCacheCatalog.locations.contains { $0.path.hasSuffix("/Xcode/Archives") })
    }

    @Test("Purgeable Space keeps Hugging Face credentials and models out of the Collector")
    func huggingFaceCredentialsAreNotCaches() throws {
        let root = UserHome.path + "/.cache"
        var tree = FileTree(rootName: root)
        let hub = tree.addNode(name: "huggingface", parent: FileTree.rootID, size: 0, isDirectory: true)
        for name in ["token", "stored_tokens", "hub"] {
            tree.addNode(name: name, parent: hub, size: 4096, isDirectory: name == "hub")
        }
        tree.rollUpDirectorySizes()
        let listing = try DirectoryListing.build(result: ScanResult(rootPath: root, tree: tree), node: FileTree.rootID, partial: false)
        #expect(listing.items.contains { $0.path == root + "/huggingface" })
        #expect(listing.caches.isEmpty)
        #expect(!listing.items.contains { $0.location == .purgeableSpace })
    }

    @Test("Hugging Face settings protect the containing cache without suppressing unrelated entries")
    func customAuthLocations() {
        let home = "/Users/Example"
        let cache = home + "/Library/Caches/pip"
        for environment in [
            ["HF_HOME": cache + "/hub-data"],
            ["HF_TOKEN_PATH": "~/Library/Caches/Pip/auth/../token"],
            ["XDG_CACHE_HOME": DataVolume.mountPoint + cache],
        ] {
            let paths = CleanableCacheCatalog.locations(home: home, environment: environment).map(\.path)
            #expect(!paths.contains(cache))
            #expect(paths.contains(home + "/Library/Caches/Homebrew"))
        }
        let sibling = ["HF_TOKEN_PATH": cache + "-other/token"]
        #expect(CleanableCacheCatalog.locations(home: home, environment: sibling).contains { $0.path == cache })
    }

    @Test("cancelling a disposal leaves unstarted items in the collector")
    func cancelDisposal() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFile("first", in: root)
        let b = try makeFile("second", in: root)
        let started = AsyncStream<Void>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        let processed = Mutex<[String]>([])
        let collector = Collector(remover: { url in
            processed.withLock { $0.append(url.path) }
            if url.path == a.path {
                started.continuation.finish()
                guard gate.wait(timeout: .now() + 5) == .success else { throw CocoaError(.userCancelled) }
            }
        })
        collector.add([a, b])
        let disposal = Task { await collector.deleteAll(.delete) }
        for await _ in started.stream {}
        disposal.cancel()
        gate.signal()
        let result = await disposal.value
        #expect(processed.withLock { $0 } == [a.path])
        #expect(result.processedCount == 1)
        #expect(result.failures.map(\.path) == [b.path])
        #expect(collector.items == [b])
        #expect(!collector.isDeleting)
    }

    @Test("collection rejects ambiguous path spellings and invalid sizes")
    func malformedTargets() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeDir("folder", in: root)
        let collector = Collector()
        for path in [folder.path + "/", root.path + "//folder", root.path + "/./folder", folder.path + "\0"] {
            collector.add(CollectedFile(path: path, name: "folder", size: 0, isDirectory: true))
        }
        collector.add(CollectedFile(path: folder.path, name: "folder", size: -1, isDirectory: true))
        #expect(collector.isEmpty)
    }

    @Test("a large batch is collected, covered by its folder, and restored by undo")
    func largeBatch() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeDir("bulk", in: root, size: 20_000)
        let files = try (0..<5_000).map { try makeFile("file-\($0).bin", in: folder.url) }
        let outside = try makeFile("outside.bin", in: root)

        let collector = Collector()
        #expect(collector.add(files + [outside]))
        #expect(collector.count == 5_001)
        #expect(!collector.add(files))
        #expect(collector.contains(path: files[4_999].path))

        collector.add(folder)
        #expect(collector.items.map(\.path) == [outside.path, folder.path])
        #expect(!collector.add([files[0]]))

        collector.undo()
        #expect(collector.count == 5_001)
        collector.remove(files[0])
        #expect(!collector.contains(path: files[0].path))
        #expect(collector.add([files[0]]))
    }

    @Test("undo restores removed items to their original positions, step by step")
    func undoRestoresOrder() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeDir("inner", in: root, size: 8)
        let files = try (0..<6).map { try makeFile("file-\($0).bin", in: $0.isMultiple(of: 2) ? folder.url : root) }
        let original = files.map(\.path)

        let collector = Collector()
        collector.add(files)
        collector.removeAll([files[1].path, files[4].path])
        #expect(collector.items.map(\.path) == [0, 2, 3, 5].map { original[$0] })
        collector.add(folder)
        #expect(collector.items.map(\.path) == [original[3], original[5], folder.path])
        collector.clear()
        #expect(collector.isEmpty)

        collector.undo()
        #expect(collector.items.map(\.path) == [original[3], original[5], folder.path])
        #expect(collector.pathSet == [original[3], original[5], folder.path])
        collector.undo()
        #expect(collector.items.map(\.path) == [0, 2, 3, 5].map { original[$0] })
        #expect(!collector.contains(path: folder.path))
        collector.undo()
        #expect(collector.items.map(\.path) == original)
        #expect(collector.pathSet == Set(original))
        collector.undo()
        #expect(collector.isEmpty)
        #expect(!collector.canUndo)
    }

    @Test("the path index answers parent and descendant questions as entries come and go")
    func pathIndex() {
        var index = PathIndex()
        index.insert("/a/b/c")
        index.insert("/a/b/c")
        index.insert("/a/bc")
        #expect(index.contains("/a/b/c"))
        #expect(!index.contains("/a/b"))
        #expect(index.containsDescendant(of: "/a/b"))
        #expect(index.containsDescendant(of: "/a"))
        #expect(!index.containsDescendant(of: "/a/b/c"))
        #expect(!index.containsDescendant(of: "/"))
        #expect(index.containsParent(of: "/a/b/c/d/e"))
        #expect(!index.containsParent(of: "/a/b/cd"))
        #expect(!index.containsParent(of: "/a/b/c"))
        index.remove("/a/b/c")
        #expect(index.contains("/a/b/c"))
        index.remove("/a/b/c")
        #expect(!index.contains("/a/b/c"))
        #expect(!index.containsDescendant(of: "/a/b"))
        #expect(index.containsDescendant(of: "/a"))
    }
}
