import Foundation
import Testing
@testable import OpenDisk

private struct FakeScanner: DiskScanning {
    let result: ScanResult

    func scan(
        path: String,
        onEvent: @escaping @Sendable (ScanEvent) -> Void
    ) async -> ScanResult {
        onEvent(.progress(ScanProgress(
            scannedBytes: result.tree.size(of: FileTree.rootID),
            itemsScanned: result.tree.nodeCount
        )))
        return result
    }
}

private final class GatedScanner: DiskScanning, Sendable {
    private let partialTree: FileTree?
    private let partialSequence: Int
    private let finalResult: ScanResult
    private let stream: AsyncStream<Void>
    private let releaseGate: @Sendable () -> Void

    init(partial: FileTree?, sequence: Int = 1, final: ScanResult) {
        partialTree = partial
        partialSequence = sequence
        finalResult = final
        var continuation: AsyncStream<Void>.Continuation!
        stream = AsyncStream { continuation = $0 }
        let captured = continuation!
        releaseGate = { captured.finish() }
    }

    func release() { releaseGate() }

    func scan(
        path: String,
        onEvent: @escaping @Sendable (ScanEvent) -> Void
    ) async -> ScanResult {
        if let partialTree {
            onEvent(.partial(PartialScanResult(sequence: partialSequence, tree: partialTree)))
        }
        for await _ in stream {}
        return finalResult
    }
}

private final class RescanGatedScanner: DiskScanning, Sendable {
    private let result: ScanResult
    private let scans = Mutex(0)
    private let gate: GatedScanner

    init(result: ScanResult) {
        self.result = result
        gate = GatedScanner(partial: nil, final: result)
    }

    func release() { gate.release() }

    func scan(
        path: String,
        onEvent: @escaping @Sendable (ScanEvent) -> Void
    ) async -> ScanResult {
        let index = scans.withLock { count in
            count += 1
            return count
        }
        if index == 1 { return result }
        return await gate.scan(path: path, onEvent: onEvent)
    }
}

private final class AvailabilityScanner: DiskScanning, Sendable {
    private let result: ScanResult
    private let state: Mutex<VolumeAvailability>
    private let held: Mutex<[CheckedContinuation<Void, Never>]> = Mutex([])
    private let holdsCheck: Bool
    private let scans = Mutex(0)

    init(result: ScanResult, availability: VolumeAvailability, holdsCheck: Bool = false) {
        self.result = result
        state = Mutex(availability)
        self.holdsCheck = holdsCheck
    }

    var scanCount: Int { scans.withLock { $0 } }
    var heldChecks: Int { held.withLock { $0.count } }

    func setAvailability(_ availability: VolumeAvailability) {
        state.withLock { $0 = availability }
    }

    func releaseChecks() {
        let waiting = held.withLock { held in
            defer { held.removeAll() }
            return held
        }
        for continuation in waiting { continuation.resume() }
    }

    func availability(of path: String) async -> VolumeAvailability {
        if holdsCheck {
            await withCheckedContinuation { continuation in
                held.withLock { $0.append(continuation) }
            }
        }
        return state.withLock { $0 }
    }

    func scan(
        path: String,
        onEvent: @escaping @Sendable (ScanEvent) -> Void
    ) async -> ScanResult {
        scans.withLock { $0 += 1 }
        return result
    }
}

@Suite("DiskAnalyzer")
@MainActor
struct DiskAnalyzerTests {
    private static func makeResult(rootPath: String) -> ScanResult {
        var tree = FileTree(rootName: rootPath)
        let docs = tree.addNode(name: "Documents", parent: FileTree.rootID, size: 0, isDirectory: true)
        tree.addNode(name: "report.pdf", parent: docs, size: 50_000, isDirectory: false)
        tree.addNode(name: "movie.mov", parent: FileTree.rootID, size: 2_000_000, isDirectory: false)
        tree.addNode(name: "tiny.txt", parent: FileTree.rootID, size: 10, isDirectory: false)
        tree.rollUpDirectorySizes()
        return ScanResult(rootPath: rootPath, tree: tree)
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool, timeout: Duration = .seconds(5)
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("shows scan results sorted largest-first, hiding sub-1KB noise")
    func scanPopulatesSortedItems() async {
        let analyzer = DiskAnalyzer(
            scanner: FakeScanner(result: Self.makeResult(rootPath: "/Volumes/Test"))
        )
        await analyzer.scanDirectory("/Volumes/Test")

        #expect(analyzer.isScanning == false)
        #expect(analyzer.rootItems.map(\.name) == ["movie.mov", "Documents", "Duplicates"])
        #expect(analyzer.rootItems.first?.size == 2_000_000)
        #expect(analyzer.rootItems[1].itemCount == 1)
    }

    @Test("navigates into a directory and back from the completed tree")
    func navigationServesTreeSlices() async {
        let analyzer = DiskAnalyzer(
            scanner: FakeScanner(result: Self.makeResult(rootPath: "/Volumes/Test"))
        )
        await analyzer.scanDirectory("/Volumes/Test")

        analyzer.navigateToPath("/Volumes/Test/Documents")
        #expect(analyzer.rootItems.map(\.name) == ["report.pdf"])
        #expect(analyzer.rootItems.first?.path == "/Volumes/Test/Documents/report.pdf")

        analyzer.navigateToPath("/Volumes/Test")
        #expect(analyzer.rootItems.count == 3)
    }

    @Test("opening a folder lists every item in it, not only the largest")
    func openedFolderListsEveryItem() async {
        let rootPath = "/Volumes/Test"
        var tree = FileTree(rootName: rootPath)
        let photos = tree.addNode(name: "Photos", parent: FileTree.rootID, size: 0, isDirectory: true)
        for index in 1...250 {
            tree.addNode(name: "IMG_\(index).jpg", parent: photos, size: Int64(index) * 4_096, isDirectory: false)
        }
        tree.rollUpDirectorySizes()
        let analyzer = DiskAnalyzer(
            scanner: FakeScanner(result: ScanResult(rootPath: rootPath, tree: tree))
        )
        await analyzer.scanDirectory(rootPath)

        analyzer.navigateToPath(rootPath + "/Photos")
        #expect(analyzer.rootItems.count == 250)
        #expect(analyzer.rootItems.first?.name == "IMG_250.jpg")
        #expect(analyzer.rootItems.last?.name == "IMG_1.jpg")
        #expect(analyzer.rootItems.reduce(0) { $0 + $1.size } == analyzer.displayedTotalBytes)
    }

    @Test("ignores navigation to paths outside the scanned tree")
    func navigationOutsideTreeIsIgnored() async {
        let analyzer = DiskAnalyzer(
            scanner: FakeScanner(result: Self.makeResult(rootPath: "/Volumes/Test"))
        )
        await analyzer.scanDirectory("/Volumes/Test")
        let before = analyzer.rootItems

        analyzer.navigateToPath("/somewhere/else")
        #expect(analyzer.rootItems == before)
    }

    @Test("streams partial results while the scan is still running")
    func partialResultsAppearMidScan() async {
        var partial = FileTree(rootName: "/Volumes/Test")
        partial.addNode(name: "Documents", parent: FileTree.rootID, size: 0, isDirectory: true)
        partial.addNode(name: "movie.mov", parent: FileTree.rootID, size: 900_000, isDirectory: false)
        partial.rollUpDirectorySizes()

        let scanner = GatedScanner(
            partial: partial, final: Self.makeResult(rootPath: "/Volumes/Test")
        )
        let analyzer = DiskAnalyzer(scanner: scanner)

        async let scanCompleted: Void = analyzer.scanDirectory("/Volumes/Test")
        await waitUntil { !analyzer.rootItems.isEmpty }

        #expect(analyzer.isScanning)
        #expect(analyzer.rootItems.map(\.name) == ["movie.mov", "Documents"])
        #expect(analyzer.rootItems.first?.size == 900_000)

        scanner.release()
        await scanCompleted

        #expect(analyzer.isScanning == false)
        #expect(analyzer.rootItems.first?.size == 2_000_000)
        #expect(analyzer.scanDuration > 0)
    }

    @Test("a scanner may number its first partial result from zero or below", arguments: [0, -3])
    func firstPartialSequenceIsUnconstrained(sequence: Int) async {
        var partial = FileTree(rootName: "/Volumes/Test")
        partial.addNode(name: "movie.mov", parent: FileTree.rootID, size: 900_000, isDirectory: false)
        partial.rollUpDirectorySizes()

        let scanner = GatedScanner(
            partial: partial, sequence: sequence, final: Self.makeResult(rootPath: "/Volumes/Test")
        )
        let analyzer = DiskAnalyzer(scanner: scanner)

        async let scanCompleted: Void = analyzer.scanDirectory("/Volumes/Test")
        await waitUntil { !analyzer.rootItems.isEmpty }

        #expect(analyzer.isScanning)
        #expect(analyzer.rootItems.map(\.name) == ["movie.mov"])

        scanner.release()
        await scanCompleted
    }

    @Test("hides tiny files and hidden empty folders in partial results, keeps unsized folders")
    func partialResultsHideNoise() async {
        var partial = FileTree(rootName: "/Volumes/Test")
        partial.addNode(name: "Documents", parent: FileTree.rootID, size: 0, isDirectory: true)
        partial.addNode(name: ".vol", parent: FileTree.rootID, size: 0, isDirectory: true)
        partial.addNode(name: ".file", parent: FileTree.rootID, size: 0, isDirectory: false)
        partial.addNode(name: "tiny.txt", parent: FileTree.rootID, size: 10, isDirectory: false)
        partial.addNode(name: "movie.mov", parent: FileTree.rootID, size: 900_000, isDirectory: false)
        partial.rollUpDirectorySizes()

        let scanner = GatedScanner(
            partial: partial, final: Self.makeResult(rootPath: "/Volumes/Test")
        )
        let analyzer = DiskAnalyzer(scanner: scanner)

        async let scanCompleted: Void = analyzer.scanDirectory("/Volumes/Test")
        await waitUntil { !analyzer.rootItems.isEmpty }

        #expect(analyzer.rootItems.map(\.name) == ["movie.mov", "Documents"])

        scanner.release()
        await scanCompleted
    }

    @Test("keeps the previous results and chart visible while rescanning the same location")
    func rescanKeepsPreviousResults() async {
        let scanner = RescanGatedScanner(result: Self.makeResult(rootPath: "/Volumes/Test"))
        let analyzer = DiskAnalyzer(scanner: scanner)
        await analyzer.scanDirectory("/Volumes/Test")
        await waitUntil { analyzer.chartRoot != nil }
        let before = analyzer.rootItems

        async let rescanCompleted: Void = analyzer.scanDirectory("/Volumes/Test")
        await waitUntil { analyzer.isScanning }

        #expect(analyzer.isScanning)
        #expect(analyzer.rootItems == before)
        #expect(analyzer.chartRoot != nil)

        scanner.release()
        await rescanCompleted
        #expect(analyzer.isScanning == false)
        #expect(analyzer.rootItems == before)
    }

    @Test("shows a skeleton of top-level names before any scan data arrives")
    func skeletonAppearsBeforeScanData() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskAnalyzerSkeleton-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Stuff", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data(count: 4_096).write(to: root.appendingPathComponent("file.bin"))
        defer { try? FileManager.default.removeItem(at: root) }

        let scanner = GatedScanner(
            partial: nil,
            final: ScanResult(rootPath: root.path, tree: FileTree(rootName: root.path))
        )
        let analyzer = DiskAnalyzer(scanner: scanner)

        async let scanCompleted: Void = analyzer.scanDirectory(root.path)
        await waitUntil { !analyzer.rootItems.isEmpty }

        #expect(analyzer.isScanning)
        #expect(analyzer.rootItems.map(\.name) == ["Stuff", "file.bin"])
        #expect(analyzer.rootItems.first?.sizeIsKnown == false)
        #expect(analyzer.rootItems.last?.sizeIsKnown == true)
        #expect(analyzer.displayedTotalBytes == analyzer.rootItems.last?.size)
        #expect(analyzer.completionVersion == 0)

        scanner.release()
        await scanCompleted
        #expect(analyzer.isScanning == false)
    }

    @Test("search finds entries anywhere in the finished tree")
    func searchFindsNestedEntries() async {
        let analyzer = DiskAnalyzer(
            scanner: FakeScanner(result: Self.makeResult(rootPath: "/Volumes/Test"))
        )
        await analyzer.scanDirectory("/Volumes/Test")

        analyzer.updateSearch(query: "REPORT", scope: .all)
        await waitUntil { !analyzer.search.results.items.isEmpty }

        #expect(analyzer.search.results.items.map(\.name) == ["report.pdf"])
        #expect(analyzer.search.results.items.first?.path == "/Volumes/Test/Documents/report.pdf")
        #expect(analyzer.search.resultsArePartial == false)
        #expect(analyzer.search.isRunning == false)

        let previousVersion = analyzer.search.version
        analyzer.updateSearch(query: "tiny", scope: .all)
        #expect(analyzer.search.version != previousVersion)
        #expect(analyzer.search.results.items.isEmpty)
        await waitUntil { analyzer.search.results.items.first?.name == "tiny.txt" }
        #expect(analyzer.search.results.totalMatches == 1)

        analyzer.updateSearch(query: "", scope: .all)
        #expect(analyzer.search.results.items.isEmpty)
        #expect(analyzer.search.results.totalMatches == 0)
    }

    @Test("collecting all visible matches reveals the next result and undo restores the original ranking")
    func searchBeyondCutoff() async throws {
        let root = "/Volumes/Test"
        var tree = FileTree(rootName: root)
        for n in 1...501 {
            let parent = tree.addNode(name: "set-\(n)", parent: 0, size: 0, isDirectory: true)
            tree.addNode(name: "photo.jpg", parent: parent, size: Int64(n) * 4096, isDirectory: false)
        }
        tree.rollUpDirectorySizes()
        let scanner = FakeScanner(result: ScanResult(rootPath: root, tree: tree))
        let analyzer = DiskAnalyzer(rootPath: root, scanner: scanner, skeleton: { _ in nil })
        await analyzer.scanDirectory(root)
        analyzer.updateSearch(query: "photo", scope: .files)
        await waitUntil { analyzer.search.state == .completed }
        let original = analyzer.search.results
        try #require(original.items.count == 500)
        #expect(original.totalMatches == 501)

        analyzer.updateSearch(query: "photo", scope: .files, excluding: Set(original.items.map(\.path)))
        await waitUntil { analyzer.search.state == .completed }
        #expect(analyzer.search.results.totalMatches == 1)
        #expect(analyzer.search.results.items.map(\.path) == [root + "/set-1/photo.jpg"])

        analyzer.updateSearch(query: "photo", scope: .files)
        await waitUntil { analyzer.search.state == .completed }
        #expect(analyzer.search.results.items == original.items)
        #expect(analyzer.search.results.totalMatches == 501)
    }

    @Test("mid-scan search answers from the partial tree, then refines")
    func searchDuringScanUsesPartialThenFinal() async {
        var partial = FileTree(rootName: "/Volumes/Test")
        partial.addNode(name: "movie.mov", parent: FileTree.rootID, size: 900_000, isDirectory: false)
        partial.rollUpDirectorySizes()

        let scanner = GatedScanner(
            partial: partial, final: Self.makeResult(rootPath: "/Volumes/Test")
        )
        let analyzer = DiskAnalyzer(scanner: scanner)

        async let scanCompleted: Void = analyzer.scanDirectory("/Volumes/Test")
        await waitUntil { !analyzer.rootItems.isEmpty }

        analyzer.updateSearch(query: "movie", scope: .all)
        await waitUntil { !analyzer.search.results.items.isEmpty }
        #expect(analyzer.search.resultsArePartial)
        #expect(analyzer.search.results.items.first?.size == 900_000)

        analyzer.updateSearch(query: "report", scope: .files)
        await waitUntil { analyzer.search.isRunning == false }
        #expect(analyzer.search.results.items.isEmpty)

        scanner.release()
        await scanCompleted

        await waitUntil { !analyzer.search.results.items.isEmpty }
        #expect(analyzer.search.results.items.map(\.name) == ["report.pdf"])
        #expect(analyzer.search.resultsArePartial == false)
    }

    @Test("a location that doesn't answer shows an error instead of scanning")
    func notRespondingLocationIsNotScanned() async {
        let scanner = AvailabilityScanner(
            result: Self.makeResult(rootPath: "/Volumes/Tablet"), availability: .notResponding
        )
        let analyzer = DiskAnalyzer(scanner: scanner)

        await analyzer.scanDirectory("/Volumes/Tablet")

        #expect(analyzer.unavailability == .notResponding)
        #expect(analyzer.isScanning == false)
        #expect(analyzer.isCheckingAvailability == false)
        #expect(analyzer.rootItems.isEmpty)
        #expect(scanner.scanCount == 0)
    }

    @Test("try again scans once the location answers")
    func retryScansAfterRecovery() async {
        let scanner = AvailabilityScanner(
            result: Self.makeResult(rootPath: "/Volumes/Tablet"), availability: .unavailable(errno: ENOTCONN)
        )
        let analyzer = DiskAnalyzer(scanner: scanner)

        await analyzer.scanDirectory("/Volumes/Tablet")
        #expect(analyzer.unavailability == .unavailable(errno: ENOTCONN))

        scanner.setAvailability(.available)
        await analyzer.scanDirectory("/Volumes/Tablet")

        #expect(analyzer.unavailability == nil)
        #expect(scanner.scanCount == 1)
        #expect(analyzer.rootItems.map(\.name) == ["movie.mov", "Documents", "Duplicates"])
    }

    @Test("a location that stops answering clears the old results on rescan")
    func rescanOfDeadLocationClearsResults() async {
        let scanner = AvailabilityScanner(
            result: Self.makeResult(rootPath: "/Volumes/Tablet"), availability: .available
        )
        let analyzer = DiskAnalyzer(scanner: scanner)
        await analyzer.scanDirectory("/Volumes/Tablet")
        #expect(!analyzer.rootItems.isEmpty)

        scanner.setAvailability(.notResponding)
        await analyzer.scanDirectory("/Volumes/Tablet")

        #expect(analyzer.unavailability == .notResponding)
        #expect(analyzer.rootItems.isEmpty)
        #expect(analyzer.displayedTotalBytes == 0)
        #expect(scanner.scanCount == 1)
    }

    @Test("waiting on a slow location shows progress, and a newer scan wins")
    func slowCheckIsSuperseded() async {
        let slow = AvailabilityScanner(
            result: Self.makeResult(rootPath: "/Volumes/Tablet"),
            availability: .notResponding, holdsCheck: true
        )
        let analyzer = DiskAnalyzer(scanner: slow)

        async let firstScan: Void = analyzer.scanDirectory("/Volumes/Tablet")
        await waitUntil { slow.heldChecks == 1 }
        #expect(analyzer.isCheckingAvailability)
        #expect(analyzer.unavailability == nil)

        slow.setAvailability(.available)
        async let secondScan: Void = analyzer.scanDirectory("/Volumes/Tablet")
        await waitUntil { slow.heldChecks == 2 }
        slow.releaseChecks()
        _ = await (firstScan, secondScan)

        #expect(analyzer.unavailability == nil)
        #expect(analyzer.isCheckingAvailability == false)
        #expect(slow.scanCount == 1)
    }

    @Test("cancellation without a replacement scan invalidates an outstanding availability check")
    func cancelDuringAvailability() async throws {
        let root = "/Volumes/Test"
        let scanner = AvailabilityScanner(result: Self.makeResult(rootPath: root), availability: .available, holdsCheck: true)
        let analyzer = DiskAnalyzer(scanner: scanner)
        let request = analyzer.startScan(root)
        await waitUntil { scanner.heldChecks == 1 }
        try #require(scanner.heldChecks == 1)

        analyzer.cancelCurrentScan()
        #expect(!analyzer.isCheckingAvailability)
        #expect(analyzer.scan.state == .cancelled)
        scanner.releaseChecks()
        await request.value

        #expect(scanner.scanCount == 0)
        #expect(analyzer.rootItems.isEmpty)
        #expect(analyzer.completionVersion == 0)
    }

    @Test("cancellation while resolving a bookmark cannot begin a scan")
    func cancelDuringAccess() async {
        let root = "/Volumes/Test"
        let scanner = AvailabilityScanner(result: Self.makeResult(rootPath: root), availability: .available)
        let analyzer = DiskAnalyzer(scanner: scanner)
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let request = analyzer.startScan(root) {
            started.continuation.finish()
            for await _ in release.stream {}
            return true
        }
        for await _ in started.stream {}
        analyzer.cancelCurrentScan()
        release.continuation.finish()
        await request.value
        #expect(scanner.scanCount == 0)
        #expect(analyzer.scan.state == .cancelled)
        #expect(analyzer.completionVersion == 0)
    }

    @Test("a failed grant stops the scan and clears previous results")
    func deniedGrant() async {
        let root = "/Volumes/Test"
        let scanner = AvailabilityScanner(result: Self.makeResult(rootPath: root), availability: .available)
        let analyzer = DiskAnalyzer(scanner: scanner)
        await analyzer.scanDirectory(root)
        await analyzer.startScan(root) { false }.value
        #expect(scanner.scanCount == 1)
        #expect(analyzer.unavailability == .unavailable(errno: EACCES))
        #expect(analyzer.rootItems.isEmpty)
        #expect(!analyzer.canFindDuplicates)
    }

    @Test("cancelling an active scan never publishes a successful completion")
    func cancelDuringTraversal() async {
        let root = "/Volumes/Test"
        let scanner = GatedScanner(partial: nil, final: Self.makeResult(rootPath: root))
        let analyzer = DiskAnalyzer(scanner: scanner)
        let request = analyzer.startScan(root)
        await waitUntil { analyzer.isScanning }
        #expect(analyzer.isScanning)
        analyzer.cancelCurrentScan()
        #expect(!analyzer.isScanning)
        #expect(analyzer.scan.startDate == nil)
        scanner.release()
        await request.value
        #expect(analyzer.scan.state == .cancelled)
        #expect(analyzer.completionVersion == 0)
    }

    @Test("the caller can cancel a request before the volume responds")
    func parentTaskCancellation() async throws {
        let root = "/Volumes/Test"
        let scanner = AvailabilityScanner(result: Self.makeResult(rootPath: root), availability: .available, holdsCheck: true)
        let analyzer = DiskAnalyzer(scanner: scanner)
        let parent = Task { await analyzer.scanDirectory(root) }
        await waitUntil { scanner.heldChecks == 1 }
        try #require(scanner.heldChecks == 1)
        parent.cancel()
        scanner.releaseChecks()
        await parent.value
        #expect(analyzer.scan.state == .cancelled)
        #expect(scanner.scanCount == 0)
        #expect(analyzer.completionVersion == 0)
    }

    @Test("the cache breakdown stays selected and refreshes from the final snapshot")
    func refreshCacheBreakdown() async throws {
        let cache = try #require(CleanableCacheCatalog.locations.first)
        let root = (cache.path as NSString).deletingLastPathComponent
        func makeTree(_ bytes: Int64) -> FileTree {
            var tree = FileTree(rootName: root)
            let directory = tree.addNode(
                name: (cache.path as NSString).lastPathComponent, parent: FileTree.rootID, size: 0, isDirectory: true
            )
            tree.addNode(name: "sample", parent: directory, size: bytes, isDirectory: false)
            tree.rollUpDirectorySizes()
            return tree
        }
        let scanner = GatedScanner(partial: makeTree(4096), final: ScanResult(rootPath: root, tree: makeTree(8192)))
        let analyzer = DiskAnalyzer(scanner: scanner, skeleton: { _ in nil })
        let scan = analyzer.startScan(root)
        await waitUntil { !analyzer.cacheEntries.isEmpty }
        #expect(!analyzer.navigateToPath(StorageLocation.freeSpace.id))
        #expect(analyzer.navigateToPath(StorageLocation.purgeableSpace.id))
        #expect(analyzer.displayedTotalBytes == 4096)
        scanner.release()
        await scan.value
        #expect(analyzer.currentLocation == .purgeableSpace)
        #expect(analyzer.displayedTotalBytes == 8192)
        #expect(analyzer.chartRoot?.size == 8192)
        #expect(analyzer.rootItems.map(\.path) == [cache.path])
        #expect(analyzer.completionVersion == 1)
    }

    @Test("when a folder vanishes during a scan, navigation returns to the final root")
    func vanishedDirectory() async throws {
        let root = "/Volumes/Test"
        var partial = FileTree(rootName: root)
        let dir = partial.addNode(name: "Removed", parent: 0, size: 0, isDirectory: true)
        for i in 0..<2000 {
            partial.addNode(name: "data\(i)", parent: dir, size: 2048, isDirectory: false)
        }
        partial.rollUpDirectorySizes()
        let scanner = GatedScanner(partial: partial, final: Self.makeResult(rootPath: root))
        let analyzer = DiskAnalyzer(scanner: scanner, skeleton: { _ in nil })
        let scan = analyzer.startScan(root)
        await waitUntil { !analyzer.rootItems.isEmpty }
        let navigated = analyzer.navigateToPath(root + "/Removed")
        scanner.release()
        await scan.value
        await waitUntil { !analyzer.isPreparingDirectory && analyzer.chartRoot?.path == root }
        #expect(navigated)
        #expect(analyzer.currentPath == root)
        #expect(analyzer.rootItems.map(\.name) == ["movie.mov", "Documents", "Duplicates"])
        #expect(analyzer.completionVersion == 1)
    }

    @Test("large directories prepare asynchronously and superseded listings never replace the active path")
    func asynchronousNavigation() async throws {
        let root = "/Volumes/Test"
        var tree = FileTree(rootName: root)
        let large = tree.addNode(name: "Large", parent: FileTree.rootID, size: 0, isDirectory: true)
        for i in 0..<10_000 {
            tree.addNode(name: "image\((i * 7919) % 10_000)", parent: large, size: 4096, isDirectory: false)
        }
        tree.rollUpDirectorySizes()
        let analyzer = DiskAnalyzer(scanner: FakeScanner(result: ScanResult(rootPath: root, tree: tree)))
        await analyzer.scanDirectory(root)
        try #require(analyzer.rootItems.first?.itemCount == 10_000)

        #expect(analyzer.navigateToPath(root + "/Large"))
        #expect(analyzer.isPreparingDirectory)
        #expect(analyzer.navigateToPath(root))
        await waitUntil { !analyzer.isPreparingDirectory && analyzer.chartRoot?.path == root }
        #expect(analyzer.currentPath == root)
        #expect(analyzer.rootItems.map(\.name) == ["Large", "Duplicates"])

        #expect(analyzer.navigateToPath(root + "/Large"))
        await waitUntil { !analyzer.isPreparingDirectory }
        #expect(analyzer.rootItems.count == 10_000)
        #expect(analyzer.rootItems.first?.name == "image0")
        #expect(analyzer.rootItems.last?.name == "image9999")
        #expect(analyzer.completionVersion == 1)
    }

    #if DEBUG
    @Test("the UI fixture waits for cancellation before traversing the replacement scan")
    func fixtureRescan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 1, count: 8192).write(to: root.appendingPathComponent("visible.bin"))

        let scanner = UITestScanner(root: root.path, pauseFirstScan: true)
        let analyzer = DiskAnalyzer(rootPath: root.path, scanner: scanner, skeleton: { _ in nil })
        defer { analyzer.cancelCurrentScan() }
        let pending = analyzer.startScan(root.path)
        await waitUntil { analyzer.rootItems.first?.name == "Pending" }
        try #require(analyzer.rootItems.first?.name == "Pending")
        analyzer.startScan(root.path)
        await waitUntil { analyzer.scan.state == .completed }
        #expect(pending.isCancelled)
        #expect(analyzer.completionVersion == 1)
        #expect(analyzer.rootItems.map(\.name) == ["visible.bin", "Duplicates"])
    }
    #endif

    @Test("completion counts only reachable items even after higher progress estimates")
    func completedScanExcludesDetachedNodes() async {
        let root = "/Volumes/Test"
        var tree = FileTree(rootName: root)
        let removed = tree.addNode(name: "old", parent: 0, size: 0, isDirectory: true)
        tree.addNode(name: "gone", parent: removed, size: 8000, isDirectory: false)
        tree.addNode(name: "visible", parent: 0, size: 4096, isDirectory: false)
        tree.removeChild(named: "old", of: 0)
        tree.rollUpDirectorySizes()
        let scanner = FakeScanner(result: ScanResult(rootPath: root, tree: tree))
        let analyzer = DiskAnalyzer(scanner: scanner, skeleton: { _ in nil })
        await analyzer.scanDirectory(root)
        #expect(analyzer.scan.progress.itemsScanned == 1)
        #expect(analyzer.scan.progress.scannedBytes == 4096)
    }
}
