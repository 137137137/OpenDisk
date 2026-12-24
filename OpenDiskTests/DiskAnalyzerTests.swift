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
    private let finalResult: ScanResult
    private let stream: AsyncStream<Void>
    private let releaseGate: @Sendable () -> Void

    init(partial: FileTree?, final: ScanResult) {
        partialTree = partial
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
            onEvent(.partial(PartialScanResult(sequence: 1, tree: partialTree)))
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
        #expect(analyzer.rootItems.map(\.name) == ["movie.mov", "Documents"])
        #expect(analyzer.rootItems.first?.size == 2_000_000)
        #expect(analyzer.rootItems.last?.itemCount == 1)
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
        #expect(analyzer.rootItems.count == 2)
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
        await waitUntil { !analyzer.searchResults.isEmpty }

        #expect(analyzer.searchResults.map(\.name) == ["report.pdf"])
        #expect(analyzer.searchResults.first?.path == "/Volumes/Test/Documents/report.pdf")
        #expect(analyzer.searchResultsArePartial == false)
        #expect(analyzer.isSearchRunning == false)

        analyzer.updateSearch(query: "tiny", scope: .all)
        await waitUntil { analyzer.searchResults.first?.name == "tiny.txt" }
        #expect(analyzer.searchTotalMatches == 1)

        analyzer.updateSearch(query: "", scope: .all)
        #expect(analyzer.searchResults.isEmpty)
        #expect(analyzer.searchTotalMatches == 0)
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
        await waitUntil { !analyzer.searchResults.isEmpty }
        #expect(analyzer.searchResultsArePartial)
        #expect(analyzer.searchResults.first?.size == 900_000)

        analyzer.updateSearch(query: "report", scope: .files)
        await waitUntil { analyzer.isSearchRunning == false }
        #expect(analyzer.searchResults.isEmpty)

        scanner.release()
        await scanCompleted

        await waitUntil { !analyzer.searchResults.isEmpty }
        #expect(analyzer.searchResults.map(\.name) == ["report.pdf"])
        #expect(analyzer.searchResultsArePartial == false)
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
        #expect(analyzer.rootItems.map(\.name) == ["movie.mov", "Documents"])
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

    @Test("project scans do not read the AI session catalog")
    func projectScansDoNotReadSessionCatalog() async {
        let calls = Mutex(0)
        let analyzer = DiskAnalyzer(
            scanner: FakeScanner(result: Self.makeResult(rootPath: "/Volumes/Test")),
            sessionHome: "/tmp/opendisk-session-home",
            sessionCatalog: { _ in
                calls.withLock { $0 += 1 }
                return SessionScanReport(groups: [], failures: [])
            }
        )

        await analyzer.scanDirectory("/Volumes/Test")
        try? await Task.sleep(for: .milliseconds(50))

        #expect(calls.withLock { $0 } == 0)
        #expect(!analyzer.rootItems.contains { $0.sessionPrune != nil })
    }

    @Test("home scans show typed session rows with non-draggable chart entries")
    func homeScanShowsTypedSyntheticSessionRows() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenDiskSessionHome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let record = SessionRecord(
            id: "old", title: "Old", modifiedAt: Date(timeIntervalSince1970: 1_000),
            sourcePath: home.appendingPathComponent("sessions.db").path, sizeBytes: 42
        )
        let group = SessionGroup(
            harness: .kimi, sourcePath: record.sourcePath, sessions: [record]
        )
        let readOnly = SessionGroup(
            harness: .codex, sourcePath: home.appendingPathComponent(".codex").path,
            sessions: [record]
        )
        let analyzer = DiskAnalyzer(
            scanner: FakeScanner(result: Self.makeResult(rootPath: home.path)),
            sessionHome: home.path,
            sessionCatalog: { _ in SessionScanReport(groups: [group, readOnly], failures: []) }
        )

        await analyzer.scanDirectory(home.path)
        await waitUntil { analyzer.collectablePurgeableFiles().contains { $0.sessionPrune != nil } }

        let collected = try #require(analyzer.collectablePurgeableFiles().first { $0.sessionPrune != nil })
        #expect(collected.sessionPrune?.harness == .kimi)
        #expect(analyzer.collectablePurgeableFiles().count == 1)
        #expect(analyzer.navigateToPath(HiddenSpaceInfo.sentinelPath))
        #expect(analyzer.rootItems.first?.sessionPrune?.homeDirectory == home)
        #expect(analyzer.rootItems.first?.isDirectory == false)
        #expect(analyzer.chartRoot?.children.first?.kind == .synthetic)
    }

    @Test("session-only scans remain reachable when reclaimable bytes are unknown")
    func zeroByteSessionGroupsAreVisible() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenDiskSessionHome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let record = SessionRecord(
            id: "old", title: "Old", modifiedAt: Date(timeIntervalSince1970: 1_000),
            sourcePath: home.appendingPathComponent("sessions.db").path
        )
        let group = SessionGroup(harness: .goose, sourcePath: record.sourcePath, sessions: [record])
        let analyzer = DiskAnalyzer(
            scanner: FakeScanner(result: Self.makeResult(rootPath: home.path)),
            sessionHome: home.path,
            sessionCatalog: { _ in SessionScanReport(groups: [group], failures: []) }
        )

        await analyzer.scanDirectory(home.path)
        await waitUntil { analyzer.collectablePurgeableFiles().contains { $0.sessionPrune != nil } }

        #expect(analyzer.rootItems.contains { $0.path == HiddenSpaceInfo.sentinelPath })
        #expect(analyzer.navigateToPath(HiddenSpaceInfo.sentinelPath))
        #expect(analyzer.rootItems.count == 1)
        #expect(analyzer.rootItems.first?.sessionPrune?.harness == .goose)
        #expect(analyzer.rootItems.first?.sizeIsKnown == false)
        #expect(analyzer.chartRoot == nil)
    }

    @Test("partial session scans retain successes and expose failures until the next scan")
    func partialSessionScanIsReportedAndReset() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenDiskSessionHome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let record = SessionRecord(
            id: "old", title: "Old", modifiedAt: Date(timeIntervalSince1970: 1_000),
            sourcePath: home.appendingPathComponent("sessions.db").path
        )
        let group = SessionGroup(harness: .goose, sourcePath: record.sourcePath, sessions: [record])
        let failure = SessionScanFailure(harness: .cursor, error: "Unreadable fixture database")
        let analyzer = DiskAnalyzer(
            scanner: FakeScanner(result: Self.makeResult(rootPath: home.path)),
            sessionHome: home.path,
            sessionCatalog: { _ in SessionScanReport(groups: [group], failures: [failure]) }
        )

        await analyzer.scanDirectory(home.path)
        await waitUntil { !analyzer.sessionScanFailures.isEmpty }

        #expect(analyzer.sessionScanFailures == [failure])
        #expect(analyzer.collectablePurgeableFiles().count == 1)
        await analyzer.scanDirectory("/Volumes/Test")
        #expect(analyzer.sessionScanFailures.isEmpty)
        #expect(analyzer.collectablePurgeableFiles().isEmpty)
    }
}
