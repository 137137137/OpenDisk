import Darwin
import Foundation
import Testing
@testable import OpenDisk

private func withScratchFolder<T>(
    isolation: isolated (any Actor)? = #isolation,
    _ body: (URL) async throws -> T
) async throws -> T {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("OpenDiskDuplicates-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: url) }
    return try await body(url.resolvingSymlinksInPath())
}

private func randomBytes(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
}

@discardableResult
private func write(_ data: Data, to folder: URL, _ name: String) throws -> String {
    let url = folder.appendingPathComponent(name)
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try data.write(to: url)
    return url.path
}

private func candidates(_ paths: [String]) -> [DuplicateFinder.Candidate] {
    paths.map { path in
        var info = stat()
        lstat(path, &info)
        return DuplicateFinder.Candidate(path: path, allocatedSize: Int64(info.st_blocks) * 512)
    }
}

private func allocatedSize(_ path: String) -> Int64 {
    var info = stat()
    lstat(path, &info)
    return Int64(info.st_blocks) * 512
}

@Suite("Duplicate finder")
struct DuplicateFinderTests {
    @Test("estimates reclaimable space from size and content samples")
    func estimatesReclaimableBytes() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(1_000_000)
            var differsBetweenSamples = content
            differsBetweenSamples[30_000] ^= 0xFF
            let a = try write(content, to: folder, "a.bin")
            let b = try write(content, to: folder, "b.bin")
            let other = try write(randomBytes(1_000_000), to: folder, "other.bin")
            let exact = try await DuplicateFinder.estimateReclaimableBytes(among: candidates([a, b, other]))
            #expect(exact == allocatedSize(b))

            let c = try write(differsBetweenSamples, to: folder, "c.bin")
            let high = try await DuplicateFinder.estimateReclaimableBytes(among: candidates([a, b, c, other]))
            #expect(high == allocatedSize(b) + allocatedSize(c))
        }
    }

    @Test("groups byte-identical files and leaves unique ones out")
    func groupsIdenticalFiles() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(200_000)
            let a = try write(content, to: folder, "a.bin")
            let b = try write(content, to: folder, "b.bin")
            let c = try write(content, to: folder, "nested/c.bin")
            let sameSize = try write(randomBytes(200_000), to: folder, "same-size.bin")
            let otherSize = try write(randomBytes(150_000), to: folder, "other-size.bin")

            let groups = try await DuplicateFinder.findDuplicates(
                among: candidates([sameSize, c, a, otherSize, b])
            )

            #expect(groups.count == 1)
            #expect(groups.first?.files.map(\.path) == [a, b, c])
            #expect(groups.first?.logicalSize == 200_000)
            #expect(groups.first?.reclaimableBytes == 2 * allocatedSize(a))
            #expect(groups.first?.sharesStorage == false)
        }
    }

    @Test("a file extended between discovery and sampling is no longer a duplicate")
    func changedAfterDiscovery() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(8192)
            let a = try write(content, to: folder, "a")
            let b = try write(content, to: folder, "b")
            let changed = Mutex(false)
            let groups = try await DuplicateFinder.findDuplicates(among: candidates([a, b])) { _ in
                changed.withLock { done in
                    guard !done else { return }
                    do {
                        try (content + Data([0])).write(to: URL(fileURLWithPath: b))
                        done = true
                    } catch { Issue.record(error) }
                }
            }
            #expect(changed.withLock { $0 })
            #expect(groups.isEmpty)
        }
    }

    @Test("collecting every copy from the duplicates list keeps one and protects it")
    @MainActor
    func collectingAllCopiesKeepsOne() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(8192)
            let paths = try ["a", "b", "c"].map { try write(content, to: folder, $0) }
            let unrelated = try write(randomBytes(4096), to: folder, "unrelated")
            let groups = try await DuplicateFinder.findDuplicates(among: candidates(paths))
            let group = try #require(groups.first)
            let files = group.files.map { CollectedFile($0.folderItem) }
            let other = CollectedFile(path: unrelated, name: "unrelated", size: 4096, isDirectory: false)

            let collector = Collector(remover: { try FileManager.default.removeItem(at: $0) })
            collector.duplicateGroups = { groups }
            #expect(collector.add(files + [other]))
            #expect(collector.items.map(\.path) == [files[1].path, files[2].path, unrelated])
            #expect(collector.blockedNotice != nil)
            #expect(!collector.add([files[0]]))

            let result = await collector.deleteAll(.delete)
            #expect(result.processedCount == 3)
            #expect(FileManager.default.fileExists(atPath: files[0].path))
            #expect(!FileManager.default.fileExists(atPath: files[1].path))
        }
    }

    @Test("a partial selection is tied to a copy that stays, and the last copy is never collected")
    @MainActor
    func partialSelectionKeepsACopy() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(8192)
            let paths = try ["a", "b", "c"].map { try write(content, to: folder, $0) }
            let groups = try await DuplicateFinder.findDuplicates(among: candidates(paths))
            let files = try #require(groups.first).files.map { CollectedFile($0.folderItem) }

            let collector = Collector(remover: { _ in Issue.record("Removed a copy whose kept file was gone") })
            collector.duplicateGroups = { groups }
            #expect(collector.add([files[1]]))
            #expect(collector.blockedNotice == nil)
            #expect(collector.add([files[0], files[2]]))
            #expect(Set(collector.items.map(\.path)).count == 2)
            let keptPath = try #require(files.map(\.path).first { !collector.contains(path: $0) })
            #expect(!collector.add([CollectedFile(path: keptPath, name: "kept", size: 8192, isDirectory: false)]))

            collector.clear()
            #expect(collector.add([files[1]]))
            try FileManager.default.removeItem(atPath: files[0].path)
            let result = await collector.deleteAll(.delete)
            #expect(result.processedCount == 0)
            #expect(FileManager.default.fileExists(atPath: files[1].path))
        }
    }

    @Test("Keep This Copy protects the surviving file through disposal")
    @MainActor
    func keepOnly() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(8192)
            let a = try write(content, to: folder, "a")
            let b = try write(content, to: folder, "b")
            let groups = try await DuplicateFinder.findDuplicates(among: candidates([a, b]))
            let group = try #require(groups.first)
            let collector = Collector(remover: { _ in Issue.record("Removed the last copy") })
            let added = collector.addDuplicates(in: group, keeping: a)
            #expect(added.map(\.path) == [b])
            collector.add(CollectedFile(path: a, name: "a", size: 8192, isDirectory: false))
            #expect(collector.items == added)
            try FileManager.default.removeItem(atPath: a)
            let result = await collector.deleteAll(.delete)
            #expect(result.processedCount == 0)
            #expect(result.failures.map(\.path) == [b])
            #expect(collector.items == added)
            collector.clear()
            #expect(collector.addDuplicates(in: group, keeping: a).isEmpty)
        }
    }

    @Test("nested folders retain every Keep This Copy check", arguments: ["a", "b", "Archive/Backups/a", "unchanged"])
    @MainActor
    func consolidatedCopies(_ changed: String) async throws {
        try await withScratchFolder { folder in
            let collector = Collector(trasher: { _ in }, remover: { _ in })
            for name in ["a", "b"] {
                let data = randomBytes(8192)
                let kept = try write(data, to: folder, name)
                let backup = try write(data, to: folder, "Archive/Backups/" + name)
                let groups = try await DuplicateFinder.findDuplicates(among: candidates([kept, backup]))
                let group = try #require(groups.first)
                #expect(collector.addDuplicates(in: group, keeping: kept).map(\.path) == [backup])
            }
            for path in ["Archive/Backups", "Archive"] {
                let url = folder.appendingPathComponent(path)
                collector.add(CollectedFile(path: url.path, name: url.lastPathComponent, size: 16384, isDirectory: true))
                #expect(collector.items.map(\.path) == [url.path])
            }
            let parent = folder.appendingPathComponent("Archive").path
            collector.add(CollectedFile(path: folder.appendingPathComponent("a").path, name: "a", size: 8192, isDirectory: false))
            #expect(collector.items.map(\.path) == [parent])
            if changed != "unchanged" {
                try write(Data([42]), to: folder, changed)
            }
            let result = await collector.deleteAll(.trash)
            #expect(result.processedCount == (changed == "unchanged" ? 1 : 0))
            #expect(result.failures.map(\.path) == (changed == "unchanged" ? [] : [parent]))
        }
    }

    @Test("Keep This Copy skips duplicates modified since comparison")
    @MainActor
    func staleDuplicate() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(8192)
            let a = try write(content, to: folder, "a")
            let b = try write(content, to: folder, "b")
            let groups = try await DuplicateFinder.findDuplicates(among: candidates([a, b]))
            let group = try #require(groups.first)
            try Data([1, 2]).write(to: URL(fileURLWithPath: b))
            let collector = Collector()
            #expect(collector.addDuplicates(in: group, keeping: a).isEmpty)
            #expect(collector.isEmpty)
        }
    }

    @Test("files that only differ in the middle are told apart by the full read")
    func fullReadCatchesMiddleDifferences() async throws {
        try await withScratchFolder { folder in
            var content = randomBytes(300_000)
            let original = try write(content, to: folder, "original.bin")
            content[150_000] ^= 0xFF
            let changed = try write(content, to: folder, "changed.bin")

            let groups = try await DuplicateFinder.findDuplicates(among: candidates([original, changed]))
            #expect(groups.isEmpty)
        }
    }

    @Test("small files are compared whole")
    func smallFilesComparedWhole() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(10_000)
            let a = try write(content, to: folder, "a.txt")
            let b = try write(content, to: folder, "b.txt")
            let different = try write(randomBytes(10_000), to: folder, "c.txt")

            let groups = try await DuplicateFinder.findDuplicates(among: candidates([a, b, different]))
            #expect(groups.map { $0.files.map(\.path) } == [[a, b]])
        }
    }

    @Test("hard links to the same file are not duplicates of each other")
    func hardLinksCountOnce() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(64_000)
            let original = try write(content, to: folder, "original.bin")
            let link = folder.appendingPathComponent("link.bin").path
            try #require(Darwin.link(original, link) == 0)

            let linkedOnly = try await DuplicateFinder.findDuplicates(among: candidates([original, link]))
            #expect(linkedOnly.isEmpty)

            let copy = try write(content, to: folder, "copy.bin")
            let groups = try await DuplicateFinder.findDuplicates(among: candidates([original, link, copy]))
            #expect(groups.map { $0.files.map(\.path) } == [[copy, original]])
        }
    }

    @Test("APFS clones share storage, so clones alone free nothing")
    func clonesShareStorage() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(500_000)
            let original = try write(content, to: folder, "original.bin")
            let clone = folder.appendingPathComponent("clone.bin").path
            try #require(clonefile(original, clone, 0) == 0, "scratch folder needs to be on APFS")

            let clonesOnly = try await DuplicateFinder.findDuplicates(among: candidates([original, clone]))
            #expect(clonesOnly.isEmpty)

            let copy = try write(content, to: folder, "copy.bin")
            let groups = try await DuplicateFinder.findDuplicates(among: candidates([original, clone, copy]))
            let group = try #require(groups.first)
            #expect(group.files.map(\.path) == [clone, copy, original])
            #expect(group.sharesStorage)
            #expect(group.reclaimableBytes == allocatedSize(copy))
        }
    }

    @Test("empty files, folders and missing paths are ignored")
    func ignoresNonFiles() async throws {
        try await withScratchFolder { folder in
            let emptyA = try write(Data(), to: folder, "a.txt")
            let emptyB = try write(Data(), to: folder, "b.txt")
            let directory = folder.appendingPathComponent("dir").path
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let missing = folder.appendingPathComponent("missing.bin").path

            let groups = try await DuplicateFinder.findDuplicates(
                among: candidates([emptyA, emptyB, directory, missing, missing])
            )
            #expect(groups.isEmpty)
        }
    }

    @Test("a cancelled search stops with CancellationError")
    func cancellation() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(1_000_000)
            let paths = try (0..<4).map { try write(content, to: folder, "copy\($0).bin") }
            let task = Task {
                try await DuplicateFinder.findDuplicates(among: candidates(paths))
            }
            task.cancel()
            await #expect(throws: CancellationError.self) {
                try await task.value
            }
        }
    }

    @Test("reports progress up to every byte it planned to read")
    func reportsProgress() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(400_000)
            let a = try write(content, to: folder, "a.bin")
            let b = try write(content, to: folder, "b.bin")
            let updates = Mutex<[DuplicateSearchProgress]>([])

            _ = try await DuplicateFinder.findDuplicates(among: candidates([a, b])) { progress in
                updates.withLock { $0.append(progress) }
            }

            let all = updates.withLock { $0 }
            #expect(all.first?.filesToCompare == 2)
            #expect(all.last?.fraction == 1)
            #expect(all.last?.bytesRead == 2 * 400_000 + 2 * 2 * Int64(DuplicateFinder.sampleSize))
        }
    }
}

@Suite("Duplicate groups")
struct DuplicateGroupTests {
    private func file(_ name: String, _ size: Int64, clone: CloneInfo? = nil) -> DuplicateFile {
        DuplicateFile(path: "/Volumes/T/" + name, allocatedSize: size, clone: clone)
    }

    @Test("separate copies free everything but one")
    func separateCopies() {
        let group = DuplicateGroup(id: "x", logicalSize: 100, files: [
            file("a", 100), file("b", 100), file("c", 100),
        ])
        #expect(group.reclaimableBytes == 200)
        #expect(!group.sharesStorage)
    }

    @Test("pure clones count once")
    func pureClones() {
        let shared = CloneInfo(cloneID: 7, privateSize: 0)
        let clonesOnly = DuplicateGroup(id: "x", logicalSize: 100, files: [
            file("a", 100, clone: shared), file("b", 100, clone: shared),
        ])
        #expect(clonesOnly.reclaimableBytes == 0)

        let withCopy = DuplicateGroup(id: "x", logicalSize: 100, files: [
            file("a", 100, clone: shared), file("b", 100, clone: shared), file("c", 100),
        ])
        #expect(withCopy.reclaimableBytes == 100)
        #expect(withCopy.sharesStorage)
    }

    @Test("a clone of something outside the group only counts its own blocks")
    func partialClone() {
        let group = DuplicateGroup(id: "x", logicalSize: 100, files: [
            file("a", 100, clone: CloneInfo(cloneID: 9, privateSize: 10)), file("b", 100),
        ])
        #expect(group.reclaimableBytes == 10)
    }
}

@Suite("Duplicate candidates")
struct DuplicateCandidateTests {
    private static let mb: Int64 = 1_048_576

    private func makeTree() -> FileTree {
        var tree = FileTree(rootName: "/Volumes/T")
        let photos = tree.addNode(name: "Photos", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "big.jpg", parent: photos, size: 3 * Self.mb, isDirectory: false)
        tree.addNode(name: "small.jpg", parent: photos, size: 4_096, isDirectory: false)
        tree.addNode(name: ".hidden.jpg", parent: photos, size: 3 * Self.mb, isDirectory: false)
        let linked = tree.addNode(name: "linked.jpg", parent: photos, size: 0, isDirectory: false)
        tree.recordHardLink(
            linked, key: FileTree.HardLinkKey(device: UInt64(1), fileID: 42), allocatedSize: 3 * Self.mb
        )
        let app = tree.addNode(name: "Tool.app", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "binary", parent: app, size: 5 * Self.mb, isDirectory: false)
        let library = tree.addNode(
            name: "Trip.photoslibrary", parent: photos, size: 0, isDirectory: true
        )
        tree.addNode(name: "master.heic", parent: library, size: 5 * Self.mb, isDirectory: false)
        let hidden = tree.addNode(name: ".Trashes", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "old.mov", parent: hidden, size: 9 * Self.mb, isDirectory: false)
        let docs = tree.addNode(name: "Docs", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "notes.txt", parent: docs, size: 2_000, isDirectory: false)
        tree.addNode(name: "movie.mov", parent: FileTree.rootID, size: 2 * Self.mb, isDirectory: false)
        tree.rollUpDirectorySizes()
        return tree
    }

    @Test("collects big files, skipping hidden items, packages and small folders")
    func collectsCandidates() {
        let tree = makeTree()
        let found = DuplicateFinder.candidates(in: tree, under: FileTree.rootID)
        #expect(Set(found.map(\.path)) == [
            "/Volumes/T/Photos/big.jpg",
            "/Volumes/T/Photos/linked.jpg",
            "/Volumes/T/movie.mov",
        ])
        #expect(found.first { $0.path.hasSuffix("linked.jpg") }?.allocatedSize == 3 * Self.mb)
    }

    @Test("only looks inside the chosen folder")
    func scopedToFolder() throws {
        let tree = makeTree()
        let photos = try #require(tree.nodeID(forPath: "/Volumes/T/Photos", rootPath: "/Volumes/T"))
        let found = DuplicateFinder.candidates(in: tree, under: photos)
        #expect(Set(found.map(\.path)) == ["/Volumes/T/Photos/big.jpg", "/Volumes/T/Photos/linked.jpg"])
    }

    @Test("skips system folders and user Libraries")
    func skippedDirectories() {
        #expect(DuplicateFinder.skipsDirectory(at: "/System"))
        #expect(DuplicateFinder.skipsDirectory(at: "/Applications"))
        #expect(DuplicateFinder.skipsDirectory(at: "/Users/adam/Library"))
        #expect(DuplicateFinder.skipsDirectory(at: "/System/Volumes/Data/Library"))
        #expect(DuplicateFinder.skipsDirectory(at: "/System/Volumes/Data/Users/adam/Library"))
        #expect(!DuplicateFinder.skipsDirectory(at: "/Users/adam/Movies"))
        #expect(!DuplicateFinder.skipsDirectory(at: "/Volumes/T/Library/Stuff"))
        #expect(!DuplicateFinder.skipsDirectory(at: "/Users/adam/Projects/Library"))
    }

    @Test("finds nothing when the search starts inside a skipped folder", arguments: [
        "Library", "Library/Caches", ".Trash", "Pictures/Trip.photoslibrary",
        "Pictures/Trip.photoslibrary/originals", "Tool.app/Contents",
    ])
    func skippedStartingFolder(folder: String) throws {
        let (tree, node) = try makeHome(with: folder)
        #expect(DuplicateFinder.candidates(in: tree, under: node).isEmpty)
    }

    @Test("still searches cloud folders kept in the user Library", arguments: [
        "Movies", "Library/Mobile Documents/com~apple~CloudDocs", "Library/CloudStorage/Dropbox/Clips",
    ])
    func searchedStartingFolder(folder: String) throws {
        let (tree, node) = try makeHome(with: folder)
        #expect(DuplicateFinder.candidates(in: tree, under: node).map(\.path) == [
            "/Users/adam/\(folder)/copy.mov",
        ])
    }

    @Test("tells folders that belong to the system apart from the user's own")
    func skippedContents() {
        for path in [
            "/System/Library", "/Library/Caches", "/Applications", "/Applications/Utilities", "/usr/local/lib",
            "/opt/homebrew", "/private/etc", "/private/var/db", "/Users/adam/Library/Application Support/App",
            "/System/Volumes/Data/Library/Caches", "/System/Volumes/Data/Users/adam/Library/Caches",
            "/Volumes/T/.Trashes/501", "/Volumes/T/Trip.photoslibrary/originals",
        ] {
            #expect(DuplicateFinder.skipsContents(of: path), "\(path)")
        }
        for path in [
            "/", "/Users", "/Users/adam", "/Users/adam/Projects/Library", "/Volumes/T", "/Volumes/T/Library/Stuff",
            "/System/Volumes/Data", "/System/Volumes/Data/Users/adam/Movies", "/tmp/clips", "/private/tmp/clips", "/private/var/folders/ab",
        ] {
            #expect(!DuplicateFinder.skipsContents(of: path), "\(path)")
        }
    }

    private func makeHome(with folder: String) throws -> (FileTree, FileTree.NodeID) {
        var tree = FileTree(rootName: "/Users/adam")
        var node = FileTree.rootID
        for name in folder.split(separator: "/") {
            node = tree.addNode(name: String(name), parent: node, size: 0, isDirectory: true)
        }
        tree.addNode(name: "copy.mov", parent: node, size: 3 * Self.mb, isDirectory: false)
        tree.rollUpDirectorySizes()
        return (tree, node)
    }

    @Test("recognizes packages by extension")
    func packages() {
        #expect(DuplicateFinder.isPackage("Xcode.app"))
        #expect(DuplicateFinder.isPackage("Photos Library.photoslibrary"))
        #expect(!DuplicateFinder.isPackage("Photos"))
        #expect(!DuplicateFinder.isPackage("backup.zip"))
    }
}

private struct FixedScanner: DiskScanning {
    let result: ScanResult

    func scan(path: String, onEvent: @escaping @Sendable (ScanEvent) -> Void) async -> ScanResult {
        result
    }
}

@Suite("DiskAnalyzer duplicates")
@MainActor
struct DiskAnalyzerDuplicateTests {
    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("finds duplicates in the scanned folder and checks again after the next scan")
    func findsAndClears() async throws {
        try await withScratchFolder { folder in
            let content = randomBytes(1_200_000)
            let a = try write(content, to: folder, "Movies/a.mov")
            let b = try write(content, to: folder, "Backup/a copy.mov")
            try write(randomBytes(1_200_000), to: folder, "Movies/other.mov")

            var tree = FileTree(rootName: folder.path)
            for path in [a, b, folder.appendingPathComponent("Movies/other.mov").path] {
                let parentName = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
                let parent = tree.child(of: FileTree.rootID, named: parentName)
                    ?? tree.addNode(name: parentName, parent: FileTree.rootID, size: 0, isDirectory: true)
                tree.addNode(
                    name: (path as NSString).lastPathComponent, parent: parent,
                    size: allocatedSize(path), isDirectory: false
                )
            }
            tree.rollUpDirectorySizes()
            let analyzer = DiskAnalyzer(scanner: FixedScanner(result: ScanResult(rootPath: folder.path, tree: tree)))
            await analyzer.scanDirectory(folder.path)
            #expect(analyzer.canFindDuplicates)

            @MainActor func row() -> FolderItem? { analyzer.rootItems.first { $0.location == .duplicateFiles } }
            await waitUntil { row()?.sizeIsKnown == true }
            #expect(row()?.size == allocatedSize(b))
            #expect(row()?.sizeIsEstimate == true)
            #expect(row()?.formattedSize.hasPrefix("~") == true)
            #expect(row().map(FileKind.description) == "Duplicates")
            let sizes = analyzer.rootItems.map(\.size)
            #expect(sizes == sizes.sorted(by: >))

            analyzer.findDuplicates(in: folder.path)
            #expect(analyzer.duplicates.isRunning)
            #expect(analyzer.duplicates.path == folder.path)
            await waitUntil { !analyzer.duplicates.isRunning }

            #expect(analyzer.duplicates.groups.map { $0.files.map(\.path) } == [[b, a]])
            #expect(row()?.size == allocatedSize(b))
            #expect(row()?.sizeIsEstimate == false)

            analyzer.findDuplicates(in: folder.appendingPathComponent("Movies").path)
            await waitUntil { !analyzer.duplicates.isRunning }
            #expect(analyzer.duplicates.groups.isEmpty)

            analyzer.findDuplicates(in: folder.path)
            await analyzer.scanDirectory(folder.path)
            #expect(analyzer.duplicates.path == folder.path)
            await waitUntil { !analyzer.duplicates.isRunning }
            #expect(analyzer.duplicates.groups.map { $0.files.map(\.path) } == [[b, a]])

            analyzer.cancelCurrentScan()
            #expect(analyzer.duplicates.path == nil)
            #expect(analyzer.duplicates.groups.isEmpty)
            #expect(!analyzer.duplicates.isRunning)
        }
    }
}
