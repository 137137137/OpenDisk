import Darwin
import Foundation
import Testing
@testable import OpenDisk

@Suite(.enabled(if: ProcessInfo.processInfo.environment["OPENDISK_BENCHMARKS"] == "1"))
struct OpenDiskBenchmarks {
    private static let filesPerFolder = 100_000
    private static let folderCount = 10
    private static let fileCount = filesPerFolder * folderCount

    private static func makeTree() -> FileTree {
        var tree = FileTree(rootName: "/benchmark")
        tree.reserveCapacity(fileCount + folderCount + 1)
        for folder in 0..<folderCount {
            let parent = tree.addNode(name: "set-\(folder)", parent: 0, size: 0, isDirectory: true)
            for index in 0..<filesPerFolder {
                let suffix = (index * 7919) % filesPerFolder
                tree.addNode(
                    name: "asset-\(folder)-\(suffix).bin", parent: parent,
                    size: Int64(index % 256 + 1) * 4096, isDirectory: false
                )
            }
        }
        return tree
    }

    @Test
    func baseline() async throws {
        var report = Report()
        try await report.measure("Build tree", "1M files") {
            let tree = Self.makeTree()
            #expect(tree.nodeCount == Self.fileCount + Self.folderCount + 1)
        }

        var tree = Self.makeTree()
        try await report.measure("Roll up sizes", "1M files") {
            tree.rollUpDirectorySizes()
            #expect(tree.itemCount == Self.fileCount + Self.folderCount)
        }

        var fragmented = tree
        for folder in 0..<3 { fragmented.removeChild(named: "set-\(folder)", of: 0) }
        try await report.measure("Compact", "30% detached") {
            var copy = fragmented
            let compacted = copy.compactIfFragmented()
            #expect(compacted && copy.itemCount == 700_007)
        }

        try await report.measure("Build search index", "1M files") {
            let index = try await SearchIndex.build(tree: tree)
            #expect(index.tree.nodeCount == tree.nodeCount)
        }
        let index = try await SearchIndex.build(tree: tree)
        try await report.measure("Common search", "1M hits") {
            let results = await index.search(query: "asset", scope: .files)
            #expect(results.totalMatches == Self.fileCount && results.items.count == SearchIndex.resultLimit)
        }
        try await report.measure("Rare search", "1 hit") {
            let results = await index.search(query: "asset-3-755.bin", scope: .files)
            #expect(results.totalMatches == 1)
        }

        let folder = try #require(tree.child(of: 0, named: "set-0"))
        try await report.measure("Sort directory", "100K files") {
            let sorted = try tree.sortedChildrenForDisplay(of: folder) { _ in true }
            #expect(sorted.count == Self.filesPerFolder)
        }
        try await report.measure("Build chart", "1M files") {
            let chart = try ChartItem.build(from: tree, at: 0, name: "benchmark", path: "/benchmark")
            #expect(chart.children.count == Self.folderCount)
        }
        var bytes = 0
        try await report.measure("Serialize cache", "1M files") {
            bytes = tree.serializedData().count
            #expect(bytes > 0)
        }
        let data = tree.serializedData()
        try await report.measure("Decode cache", "\(bytes) bytes") {
            let decoded = FileTree(serializedData: data)
            #expect(decoded?.nodeCount == tree.nodeCount)
        }
        try await measureDuplicates(report: &report)
        try report.publish()
    }

    private func measureDuplicates(report: inout Report) async throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("OpenDiskBenchmark-\(UUID())")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        var candidates: [DuplicateFinder.Candidate] = []
        for pair in 1...8 {
            let data = Data(repeating: UInt8(pair), count: 1 << 20)
            for copy in 1...2 {
                let url = folder.appendingPathComponent("\(pair)-\(copy).bin")
                try data.write(to: url)
                candidates.append(.init(path: url.path, allocatedSize: Int64(data.count)))
            }
        }
        try await report.measure("Compare duplicates", "16 MiB, 8 pairs") {
            let groups = try await DuplicateFinder.findDuplicates(among: candidates)
            #expect(groups.count == 8)
        }
    }
}

private struct Report {
    private var rows = [
        "## OpenDisk benchmarks",
        "",
        "| Operation | Workload | Median (ms) | Process peak (MiB) |",
        "| --- | --- | ---: | ---: |",
    ]

    mutating func measure(_ name: String, _ workload: String, run: () async throws -> Void) async throws {
        try await run()
        var samples: [Double] = []
        for _ in 0..<3 {
            let start = ContinuousClock.now
            try await run()
            let elapsed = (ContinuousClock.now - start).components
            samples.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
        }
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw POSIXError(.EIO) }
        let median = String(format: "%.2f", samples.sorted()[1])
        rows.append("| \(name) | \(workload) | \(median) | \(usage.ru_maxrss / 1_048_576) |")
    }

    func publish() throws {
        let markdown = rows.joined(separator: "\n") + "\n\nOne warm-up and three timed runs. Peak RSS is cumulative for the test process.\n"
        print(markdown)
        if let path = ProcessInfo.processInfo.environment["GITHUB_STEP_SUMMARY"] {
            try markdown.write(toFile: path, atomically: false, encoding: .utf8)
        }
    }
}
