import Foundation
import Testing
@testable import OpenDisk

@Suite("Hidden space")
struct HiddenSpaceTests {
    private static let gb: Int64 = 1_000_000_000

    private func hidden(
        total: Int64 = 1000, free: Int64 = 100, available: Int64 = 180, scanned: Int64 = 700,
        volumes: [HiddenSpace.Volume] = [], unreadable: Int = 0, snapshots: Int = 0
    ) -> HiddenSpace {
        HiddenSpace(
            capacity: VolumeCapacity(
                total: total * Self.gb, free: free * Self.gb, availableForImportantUsage: available * Self.gb
            ),
            scannedBytes: scanned * Self.gb, volumes: volumes, unreadableDirectories: unreadable, snapshotCount: snapshots
        )
    }

    @Test("scanned, hidden and free space add up to the whole disk")
    func accountsForTheDisk() {
        let result = hidden(volumes: [.init(path: "/Volumes/Work", usedBytes: 30 * Self.gb)])
        #expect(result.purgeableBytes == 80 * Self.gb)
        #expect(result.volumes == [.init(path: "/Volumes/Work", usedBytes: 30 * Self.gb)])
        #expect(result.hiddenPurgeableBytes == 80 * Self.gb)
        #expect(result.unreadableBytes == 90 * Self.gb)
        let shown = result.items.reduce(0) { $0 + $1.size }
        #expect(700 * Self.gb + shown + 100 * Self.gb == 1000 * Self.gb)
    }

    @Test("a scan larger than the used space leaves no hidden space")
    func scanLargerThanUsed() {
        let result = hidden(scanned: 900, volumes: [.init(path: "/Volumes/Work", usedBytes: Self.gb)])
        #expect(result.items.isEmpty)
        #expect(result.purgeableItem != nil)
    }

    @Test("purgeable space the scan already counted doesn't hide the rest of the gap")
    func purgeableOverlapsScan() {
        let result = hidden(total: 995, free: 112, available: 192, scanned: 815)
        #expect(result.hiddenPurgeableBytes == 68 * Self.gb)
        #expect(result.unreadableBytes == 0)
        #expect(result.purgeableItem?.size == 80 * Self.gb)
    }

    @Test("other volumes never exceed the space that is missing")
    func volumesAreCapped() {
        let result = hidden(volumes: [.init(path: "/Volumes/Work", usedBytes: 500 * Self.gb)])
        #expect(result.items.map(\.size) == [200 * Self.gb])
    }

    @Test("a disk with nothing purgeable has no system entry")
    func nothingPurgeable() {
        #expect(hidden(available: 0).purgeableItem == nil)
    }

    @Test("volumes share space only within one APFS container")
    func sharedContainer() {
        func mount(_ path: String, _ device: String, _ type: String = "apfs") -> VolumeAttributes.Mount {
            VolumeAttributes.Mount(path: path, fileSystem: type, flags: 0, device: device)
        }
        let mounts = [
            mount("/", "/dev/disk3s1s1"), mount("/System/Volumes/Data", "/dev/disk3s5"),
            mount("/System/Volumes/VM", "/dev/disk3s6"), mount("/Volumes/Work", "/dev/disk3s7"),
            mount("/Volumes/Other", "/dev/disk30s1"), mount("/Volumes/USB", "/dev/disk4s2", "hfs"),
            mount("/Volumes/USB 2", "/dev/disk4s3", "hfs"),
            mount("/Volumes/Snapshot", "com.apple.TimeMachine.local@/dev/disk3s5"),
        ]
        #expect(HiddenSpace.otherVolumes(sharing: "/", mounts: mounts) == ["/Volumes/Work"])
        #expect(HiddenSpace.otherVolumes(sharing: "/Volumes/Other", mounts: mounts).isEmpty)
        #expect(HiddenSpace.otherVolumes(sharing: "/Volumes/USB", mounts: mounts).isEmpty)
        #expect(HiddenSpace.otherVolumes(sharing: "/Users", mounts: mounts).isEmpty)
    }

    @Test("snapshot output counts only snapshot names")
    func snapshotOutput() {
        let output = "Snapshots for disk /:\ncom.apple.TimeMachine.2026-12-27-130400.local\ncom.apple.os.update-8B\n"
        #expect(HiddenSpace.snapshotCount(in: output) == 2)
        #expect(HiddenSpace.snapshotCount(in: "Snapshots for disk /:\n") == 0)
    }

    @Test("a folder inside a volume has no hidden space")
    func foldersAreSkipped() async {
        let found = await HiddenSpace.measure(.init(
            rootPath: NSTemporaryDirectory(), scannedBytes: 0, unreadableDirectories: 0
        ))
        #expect(found == nil)
    }

    @Test("the used size of the startup volume is readable")
    func usedBytes() throws {
        let used = try #require(VolumeAttributes.usedBytes(ofVolumeAt: "/"))
        let capacity = try #require(DeviceMonitor.volumeCapacity(ofPath: "/"))
        #expect(used > 0 && used < capacity.total)
    }

    @Test("virtual identifiers survive a round trip and never become file paths")
    func identifiers() {
        for location: StorageLocation in [
            .hiddenSpace, .systemPurgeable, .unreadableSpace, .otherVolume("/Volumes/Work"), .purgeableSpace,
        ] {
            #expect(StorageLocation(id: location.id) == location)
            #expect(location.filePath == nil)
        }
        #expect(StorageLocation.otherVolume("/Volumes/Work").displayName == "Work")
    }

    @Test("rows appear after the scan, open, and leave the listing in size order")
    @MainActor
    func rowsInAnalyzer() async throws {
        let root = "/Volumes/Test"
        var tree = FileTree(rootName: root)
        tree.addNode(name: "large", parent: FileTree.rootID, size: 700 * Self.gb, isDirectory: false)
        tree.addNode(name: "small", parent: FileTree.rootID, size: 4096, isDirectory: false)
        tree.rollUpDirectorySizes()
        let measured = hidden(unreadable: 3, snapshots: 2)
        let analyzer = DiskAnalyzer(
            rootPath: root, scanner: FixedScanner(result: ScanResult(rootPath: root, tree: tree)),
            skeleton: { _ in nil }, measureHiddenSpace: { _ in measured }
        )
        await analyzer.scanDirectory(root)
        for _ in 0..<500 where analyzer.hiddenSpace == nil { try await Task.sleep(for: .milliseconds(10)) }
        let locations = analyzer.rootItems.map(\.location)
        #expect(locations.prefix(3) == [.file(root + "/large"), .hiddenSpace, .purgeableSpace])
        #expect(analyzer.navigateToPath(StorageLocation.hiddenSpace.id))
        #expect(analyzer.rootItems.map(\.location) == [.unreadableSpace, .systemPurgeable])
        #expect(analyzer.displayedTotalBytes == 200 * Self.gb)
        #expect(analyzer.chartRoot?.children.map(\.kind) == [.synthetic, .synthetic])
        #expect(!analyzer.navigateToPath(StorageLocation.unreadableSpace.id))
        #expect(analyzer.navigateToPath(StorageLocation.purgeableSpace.id))
        #expect(analyzer.rootItems.map(\.location) == [.systemPurgeable])
        #expect(analyzer.navigateToPath(root))
        #expect(analyzer.rootItems.contains { $0.location == .hiddenSpace })
    }

    @Test("collecting every cache keeps the row while macOS still has purgeable space")
    func collectedCaches() throws {
        let cache = CollectedFile(path: "/test/cache", name: "Cache", size: 10, isDirectory: true)
        func isShown(system: Int64) throws -> Bool {
            var items: [FolderItem] = []
            DirectoryListing.placePurgeable(caches: [cache], system: system, in: &items)
            let listing = try AnalysisListing.prepare(
                request: .init(
                    path: "/test", mode: .directory, version: 1, sort: FileListSort(), collected: [cache.path],
                    metadataVersion: 0, showsKind: false
                ),
                items: items, groups: [], caches: [cache], metadata: [:]
            )
            return !listing.items.isEmpty
        }
        #expect(try isShown(system: 5))
        #expect(try !isShown(system: 0))
    }

    @Test("rows are ordered around entries whose size is still unknown")
    func unknownSizes() {
        var items = [
            FolderItem(name: "a", path: "/a", size: 500, isDirectory: true, itemCount: 0),
            FolderItem(
                name: "Duplicates", path: StorageLocation.duplicateFiles.id, size: 0, isDirectory: true,
                itemCount: 0, sizeIsKnown: false
            ),
            FolderItem(name: "b", path: "/b", size: 400, isDirectory: true, itemCount: 0),
            FolderItem(name: "c", path: "/c", size: 10, isDirectory: true, itemCount: 0),
        ]
        DirectoryListing.placePurgeable(caches: [], system: 300, in: &items)
        DirectoryListing.placeHidden([FolderItem(name: "h", path: "/h", size: 200, isDirectory: false, itemCount: 0)], in: &items)
        #expect(items.filter(\.sizeIsKnown).map(\.size) == [500, 400, 300, 200, 10])
    }

    @Test("excluded items are never reported as hidden, while purgeable space still is")
    func exclusions() {
        let result = HiddenSpace(
            capacity: VolumeCapacity(total: 1000 * Self.gb, free: 100 * Self.gb, availableForImportantUsage: 180 * Self.gb),
            scannedBytes: nil, volumes: [.init(path: "/Volumes/Work", usedBytes: Self.gb)],
            unreadableDirectories: 5, snapshotCount: 0
        )
        #expect(result.items.isEmpty)
        #expect(result.purgeableItem?.size == 80 * Self.gb)
    }

    @Test("the startup volume can be measured")
    func measureStartupVolume() async throws {
        let found = try #require(await HiddenSpace.measure(.init(rootPath: "/", scannedBytes: 0, unreadableDirectories: 0)))
        #expect(found.items.reduce(0) { $0 + $1.size } > 0)
    }

    @Test("an estimate of zero has no approximation mark")
    func zeroEstimate() {
        var item = FolderItem(name: "a", path: "/a", size: 0, isDirectory: false, itemCount: 0)
        item.sizeIsEstimate = true
        #expect(!item.formattedSize.hasPrefix("~"))
    }
}

private struct FixedScanner: DiskScanning {
    let result: ScanResult

    func scan(path: String, onEvent: @escaping @Sendable (ScanEvent) -> Void) async -> ScanResult { result }
}
