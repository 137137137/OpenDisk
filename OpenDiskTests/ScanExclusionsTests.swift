import Foundation
import Testing
@testable import OpenDisk

@Suite("Scan exclusions", .serialized)
struct ScanExclusionsTests {
    private let home = "/Users/tester"

    @Test("normalizes whitespace, tilde, trailing slashes and duplicates")
    func normalizes() {
        let exclusions = ScanExclusions(
            patterns: ["  node_modules ", "~/VMs/", "node_modules", "", "   ", "/", "*", "/*/"], home: home
        )
        #expect(exclusions.patterns == ["node_modules", "/Users/tester/VMs"])
    }

    @Test("a plain name matches anywhere, a glob matches names")
    func nameMatching() {
        let exclusions = ScanExclusions(patterns: ["node_modules", "*.vmdk"], home: home)
        #expect(exclusions.excludes(name: "node_modules", inDirectory: "/a/b"))
        #expect(exclusions.excludes(name: "disk.vmdk", inDirectory: "/x"))
        #expect(!exclusions.excludes(name: "node_modules2", inDirectory: "/a"))
        #expect(!exclusions.excludes(name: "disk.vmdk.txt", inDirectory: "/a"))
    }

    @Test("a path matches only that location")
    func pathMatching() {
        let exclusions = ScanExclusions(patterns: ["~/VMs", "/Volumes/*/Backups"], home: home)
        #expect(exclusions.excludes(name: "VMs", inDirectory: "/Users/tester"))
        #expect(!exclusions.excludes(name: "VMs", inDirectory: "/Users/other"))
        #expect(exclusions.excludes(name: "Backups", inDirectory: "/Volumes/Data"))
        #expect(!exclusions.excludes(name: "Backups", inDirectory: "/Volumes/Data/sub"))
    }

    @Test("paths match through the Data volume alias")
    func dataVolumeAlias() {
        let exclusions = ScanExclusions(patterns: ["/Users/tester/VMs"], home: home)
        #expect(exclusions.excludes(name: "VMs", inDirectory: "/System/Volumes/Data/Users/tester"))
    }

    @Test("paths at the volume root and Data volume paths match")
    func rootAndDataVolumePatterns() {
        let exclusions = ScanExclusions(
            patterns: ["/Volumes", "/System/Volumes/Data/Users/tester/VMs"], home: home
        )
        #expect(exclusions.patterns == ["/Volumes", "/Users/tester/VMs"])
        #expect(exclusions.excludes(name: "Volumes", inDirectory: "/"))
        #expect(exclusions.excludes(name: "Volumes", inDirectory: "/System/Volumes/Data"))
        #expect(!exclusions.excludes(name: "Volumes", inDirectory: "/System"))
        #expect(exclusions.excludes(name: "VMs", inDirectory: "/Users/tester/"))
    }

    @Test("empty exclusions never match and filter nothing")
    func emptyIsNoop() {
        #expect(!ScanExclusions.none.excludes(name: "anything", inDirectory: "/"))
        #expect(ScanExclusions.none.fingerprint.isEmpty)
    }

    @Test("fingerprint ignores order")
    func fingerprintIsOrderIndependent() {
        let a = ScanExclusions(patterns: ["a", "b"], home: home)
        let b = ScanExclusions(patterns: ["b", "a"], home: home)
        #expect(a.fingerprint == b.fingerprint)
        #expect(a.fingerprint != ScanExclusions(patterns: ["a"], home: home).fingerprint)
    }

    @Test("stored list round-trips through UserDefaults")
    func storedList() throws {
        let suite = "ScanExclusionsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["node_modules", " /tmp/x/ "], forKey: ScanExclusionStore.defaultsKey)
        #expect(ScanExclusions.stored(defaults: defaults).patterns == ["node_modules", "/tmp/x"])
    }

    private func withTemporaryTree(_ body: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScanExclusionsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root)
    }

    private func makeProject(in root: URL) throws {
        let fm = FileManager.default
        let modules = root.appendingPathComponent("app/node_modules/dep", isDirectory: true)
        let vms = root.appendingPathComponent("vms", isDirectory: true)
        try fm.createDirectory(at: modules, withIntermediateDirectories: true)
        try fm.createDirectory(at: vms, withIntermediateDirectories: true)
        try Data(count: 1 << 20).write(to: modules.appendingPathComponent("big.bin"))
        try Data(count: 1 << 20).write(to: vms.appendingPathComponent("disk.vmdk"))
        try Data(count: 8_192).write(to: root.appendingPathComponent("app/main.swift"))
        try Data(count: 4_096).write(to: root.appendingPathComponent("keep.txt"))
    }

    private func scanSize(_ root: URL, _ exclusions: ScanExclusions) async -> (size: Int64, tree: FileTree) {
        var tree = await TraversalScanner.scan(
            path: root.path, rootName: root.path, exclusions: exclusions,
            metrics: ScanMetrics(), isCancelled: { false }
        )
        tree.rollUpDirectorySizes()
        return (tree.size(of: FileTree.rootID), tree)
    }

    @Test("a full scan skips excluded names and paths and does not count their size")
    func fullScanHonorsExclusions() async throws {
        try await withTemporaryTree { root in
            try makeProject(in: root)
            let all = await scanSize(root, .none)
            #expect(all.size >= 2 << 20)

            let byName = await scanSize(root, ScanExclusions(patterns: ["node_modules"]))
            #expect(byName.size <= all.size - (1 << 20))
            #expect(byName.tree.nodeID(forPath: root.path + "/app/node_modules", rootPath: root.path) == nil)
            #expect(byName.tree.nodeID(forPath: root.path + "/vms", rootPath: root.path) != nil)

            let both = await scanSize(root, ScanExclusions(patterns: ["node_modules", root.path + "/vms"]))
            #expect(both.size <= all.size - (2 << 20))
            #expect(both.tree.nodeID(forPath: root.path + "/vms", rootPath: root.path) == nil)

            let byGlob = await scanSize(root, ScanExclusions(patterns: ["*.vmdk"]))
            #expect(byGlob.size <= all.size - (1 << 20))
            #expect(byGlob.tree.nodeID(forPath: root.path + "/vms/disk.vmdk", rootPath: root.path) == nil)
        }
    }

    @Test("an incremental directory update drops excluded entries")
    func incrementalHonorsExclusions() async throws {
        try await withTemporaryTree { root in
            try makeProject(in: root)
            let metrics = ScanMetrics()
            let initial = await TraversalScanner.scan(
                path: root.path, rootName: root.path, metrics: metrics, isCancelled: { false }
            )
            var rolledBefore = initial
            rolledBefore.rollUpDirectorySizes()
            let before = rolledBefore.size(of: FileTree.rootID)
            let live = Mutex(initial)
            let device = try #require(VolumeAttributes.deviceID(ofPath: root.path))

            let changes = FSEventsChangeJournal.Changes(
                changedDirectories: [root.path], subtreesToRescan: [root.path + "/app", root.path + "/vms"]
            )
            let applied = await IncrementalUpdater.apply(
                changes, to: live, rootPath: root.path, allowedDevices: [device],
                exclusions: ScanExclusions(patterns: ["node_modules", "*.vmdk"]),
                newInodesSince: .distantPast, metrics: metrics, isCancelled: { false }
            )
            #expect(applied)
            var after = live.withLock { $0 }
            after.rollUpDirectorySizes()
            #expect(after.size(of: FileTree.rootID) <= before - (2 << 20))
            #expect(after.nodeID(forPath: root.path + "/app/node_modules", rootPath: root.path) == nil)
        }
    }

    @Test("a rescan with a saved scan finishes with the full tree and honours cancellation")
    func rescanRacesUpdateAndFullScan() async throws {
        try await withTemporaryTree { root in
            try makeProject(in: root)
            let tree = await scanSize(root, .none).tree
            let header = ScanCache.Header(
                eventID: FSEventsChangeJournal.currentEventID, capturedAt: Date(), fullScanSeconds: 1
            )
            ScanCache.save(tree: tree, forRoot: root.path, exclusions: .none, header: header)
            defer {
                if let url = ScanCache.cacheFileURL(forRoot: root.path, exclusions: .none) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            var devices: Set<dev_t> = []
            if let device = VolumeAttributes.deviceID(ofPath: root.path) { devices.insert(device) }

            let metrics = ScanMetrics()
            let rescanned = await ScanEngine.scanRootTreeUsingCache(
                path: root.path, rootName: root.path, allowedDevices: devices,
                exclusions: .none, metrics: metrics, isCancelled: { false }, registerPartial: { _ in }
            )
            #expect(rescanned.itemCount == tree.itemCount)
            #expect(metrics.snapshot().phase == .scanning)

            let stopped = await ScanEngine.scanRootTreeUsingCache(
                path: root.path, rootName: root.path, allowedDevices: devices,
                exclusions: .none, metrics: ScanMetrics(), isCancelled: { true }, registerPartial: { _ in }
            )
            #expect(stopped.itemCount <= tree.itemCount)
        }
    }

    @Test("caches built under different exclusions do not collide")
    func cacheKeyedByExclusions() async throws {
        try await withTemporaryTree { root in
            try makeProject(in: root)
            let tree = await scanSize(root, .none).tree
            let header = ScanCache.Header(eventID: 1, capturedAt: Date(), fullScanSeconds: 1)
            let exclusions = ScanExclusions(patterns: ["node_modules"])
            ScanCache.save(tree: tree, forRoot: root.path, exclusions: exclusions, header: header)
            defer {
                for variant in [exclusions, .none] {
                    if let url = ScanCache.cacheFileURL(forRoot: root.path, exclusions: variant) {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            }
            #expect(ScanCache.peek(forRoot: root.path, exclusions: exclusions) != nil)
            #expect(ScanCache.peek(forRoot: root.path, exclusions: .none) == nil)
            let entry = try #require(ScanCache.load(forRoot: root.path, exclusions: exclusions))
            #expect(entry.tree.nodeCount == tree.nodeCount)
            let opened = try #require(ScanCache.open(forRoot: root.path, exclusions: exclusions))
            var replacement = FileTree(rootName: root.path)
            replacement.addNode(name: "only.bin", parent: FileTree.rootID, size: 1, isDirectory: false)
            ScanCache.save(
                tree: replacement, forRoot: root.path, exclusions: exclusions,
                header: ScanCache.Header(eventID: 2, capturedAt: Date(), fullScanSeconds: 1)
            )
            let pinned = try #require(opened.entry())
            #expect(opened.header.eventID == 1)
            #expect(pinned.header.eventID == 1)
            #expect(pinned.tree.nodeCount == tree.nodeCount)
            #expect(ScanCache.open(forRoot: root.path, exclusions: exclusions)?.header.eventID == 2)
            ScanCache.save(tree: tree, forRoot: root.path, exclusions: exclusions, header: header)
            let url = try #require(ScanCache.cacheFileURL(forRoot: root.path, exclusions: exclusions))
            let original = try Data(contentsOf: url)
            for (offset, value) in [(12, Double.nan), (20, Double.infinity), (20, -1.0)] {
                var damaged = original
                withUnsafeBytes(of: value) { damaged.replaceSubrange(offset..<(offset + $0.count), with: $0) }
                try damaged.write(to: url, options: .atomic)
                #expect(ScanCache.peek(forRoot: root.path, exclusions: exclusions) == nil)
                #expect(ScanCache.load(forRoot: root.path, exclusions: exclusions) == nil)
            }
        }
    }
}
