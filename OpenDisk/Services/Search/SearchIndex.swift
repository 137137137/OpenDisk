import Foundation

enum SearchScope: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case folders = "Folders"
    case files = "Files"
    var id: String { rawValue }
}

/// Searches folded filenames in a single tree snapshot.
///
/// Each partition keeps a bounded heap. Both admission and merging use descending size,
/// then ascending filename and full path so equal-size matches survive the cutoff consistently.
struct SearchIndex: Sendable {
    static let resultLimit = 500

    let tree: FileTree
    private let blob: [UInt8]
    private let offsets: [Int]
    private let reachable: [Bool]
    private let sizes: [Int64]
    private let directoryFlags: [Bool]

    private struct UncheckedSendableBuffer<Element>: @unchecked Sendable {
        let base: UnsafeMutableBufferPointer<Element>
    }

    static func build(tree: FileTree) async throws -> SearchIndex {
        let cancellation = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await inBackground { try SearchIndex(tree: tree, cancellation: cancellation) }
        } onCancel: {
            cancellation.cancel()
        }
    }

    init(tree: FileTree, cancellation: CancellationFlag = CancellationFlag()) throws {
        try Task.checkCancellation()
        let count = tree.nodeCount
        let chunkSize = 131_072
        let chunkCount = max(1, (count + chunkSize - 1) / chunkSize)

        var chunkBlobs = [[UInt8]](repeating: [], count: chunkCount)
        var chunkLengths = [[Int32]](repeating: [], count: chunkCount)
        chunkBlobs.withUnsafeMutableBufferPointer { blobsOut in
            chunkLengths.withUnsafeMutableBufferPointer { lengthsOut in
                let blobs = UncheckedSendableBuffer<[UInt8]>(base: blobsOut)
                let allLengths = UncheckedSendableBuffer<[Int32]>(base: lengthsOut)
                DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
                    guard !cancellation.isCancelled else { return }
                    let low = chunk * chunkSize
                    let high = min(count, low + chunkSize)
                    var local = [UInt8]()
                    local.reserveCapacity((high - low) * 24)
                    var lengths = [Int32]()
                    lengths.reserveCapacity(high - low)
                    for id in low..<high {
                        if id.isMultiple(of: 4096), cancellation.isCancelled { return }
                        let start = local.count
                        Self.appendFolded(tree.name(of: FileTree.NodeID(id)), to: &local)
                        local.append(0)
                        lengths.append(Int32(local.count - start))
                    }
                    blobs.base[chunk] = local
                    allLengths.base[chunk] = lengths
                }
            }
        }

        guard !cancellation.isCancelled else { throw CancellationError() }
        let totalBytes = chunkBlobs.reduce(0) { $0 + $1.count }
        var stitched = [UInt8]()
        stitched.reserveCapacity(totalBytes)
        for chunk in chunkBlobs.indices {
            try Task.checkCancellation()
            stitched.append(contentsOf: chunkBlobs[chunk])
            chunkBlobs[chunk] = []
        }

        var offsets = [Int](repeating: 0, count: count + 1)
        var running = 0
        var nameIndex = 0
        for chunk in chunkLengths.indices {
            try Task.checkCancellation()
            for length in chunkLengths[chunk] {
                offsets[nameIndex] = running
                running += Int(length)
                nameIndex += 1
            }
            chunkLengths[chunk] = []
        }
        offsets[count] = running

        self.tree = tree
        self.blob = stitched
        self.offsets = offsets
        self.reachable = try tree.reachabilityBitmap(checkCancellation: Task.checkCancellation)
        (self.sizes, self.directoryFlags) = try tree.sizeAndKindArrays()
    }

    private static func fold(_ s: String) -> String {
        s.lowercased().precomposedStringWithCanonicalMapping
    }

    private static func appendFolded(_ name: String, to out: inout [UInt8]) {
        var name = name
        let handled = name.withUTF8 { bytes -> Bool in
            var hasUpper = false
            for byte in bytes {
                if byte >= 0x80 { return false }
                if byte >= 0x41 && byte <= 0x5A { hasUpper = true }
            }
            if hasUpper {
                for byte in bytes {
                    out.append(byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte)
                }
            } else {
                out.append(contentsOf: bytes)
            }
            return true
        }
        if !handled {
            out.append(contentsOf: fold(name).utf8)
        }
    }

    struct Results: Sendable {
        let items: [FolderItem]
        let totalMatches: Int

        static let empty = Results(items: [], totalMatches: 0)
    }

    private struct ChunkResult {
        let entries: [SearchHeap.Entry]
        let matched: Int
    }

    private struct Exclusions: Sendable {
        let paths: Set<String>
        let names: Set<String>

        init(_ paths: Set<String>) {
            self.paths = paths
            names = Set(paths.map { ($0 as NSString).lastPathComponent })
        }

        func contains(_ id: FileTree.NodeID, in tree: FileTree) -> Bool {
            !names.isEmpty && names.contains(tree.name(of: id)) && paths.contains(tree.path(of: id))
        }
    }

    /// Counts uncollected matches and returns the largest 500.
    ///
    /// Exact path exclusions apply before ranking so collected entries never consume result slots.
    func search(query: String, scope: SearchScope, excluding paths: Set<String> = []) async -> Results {
        guard !Task.isCancelled, !query.utf8.contains(0) else { return .empty }
        var tokens = Self.fold(query)
            .split(whereSeparator: \.isWhitespace)
            .map { Array($0.utf8) }
        guard !tokens.isEmpty, tree.nodeCount > 1 else { return .empty }
        tokens.sort { $0.count > $1.count }
        let primary = tokens[0]
        let secondary = Array(tokens.dropFirst())

        let exclusions = Exclusions(paths)
        let count = tree.nodeCount
        let chunkSize = 262_144
        let chunkCount = (count + chunkSize - 1) / chunkSize

        let (heap, total) = await withTaskGroup(of: ChunkResult?.self) { group in
            for chunk in 0..<chunkCount {
                let names = (chunk * chunkSize)..<min(count, (chunk + 1) * chunkSize)
                group.addTask {
                    sweep(names: names, primary: primary, secondary: secondary, scope: scope, exclusions: exclusions)
                }
            }
            var heap = SearchHeap(tree: tree, capacity: Self.resultLimit)
            var total = 0
            for await chunkResult in group {
                guard let chunkResult else { continue }
                total += chunkResult.matched
                for entry in chunkResult.entries {
                    heap.offer(size: entry.size, id: entry.id)
                }
            }
            return (heap, total)
        }
        if Task.isCancelled { return .empty }

        let ranked = heap.entries.sorted(by: heap.precedes)
        let items = ranked.map { entry in
            FolderItem(
                name: tree.name(of: entry.id),
                path: tree.path(of: entry.id),
                size: entry.size,
                isDirectory: tree.isDirectory(entry.id),
                itemCount: tree.isDirectory(entry.id) ? tree.childCount(of: entry.id) : 0
            )
        }
        return Results(items: items, totalMatches: total)
    }

    private func sweep(
        names: Range<Int>, primary: [UInt8], secondary: [[UInt8]], scope: SearchScope, exclusions: Exclusions
    ) -> ChunkResult? {
        var heap = SearchHeap(tree: tree, capacity: Self.resultLimit)
        var matched = 0
        var cancelled = false

        blob.withUnsafeBufferPointer { blobBuffer in
            offsets.withUnsafeBufferPointer { offset in
                reachable.withUnsafeBufferPointer { reach in
                    sizes.withUnsafeBufferPointer { size in
                        directoryFlags.withUnsafeBufferPointer { isDir in
                            primary.withUnsafeBufferPointer { needleBuffer in
                        guard let base = blobBuffer.baseAddress,
                              let needle = needleBuffer.baseAddress else { return }
                        let needleLength = needleBuffer.count
                        var nameIndex = names.lowerBound
                        var cursor = offset[names.lowerBound]
                        let end = offset[names.upperBound]
                        var hits = 0

                        while cursor < end {
                            guard let found = memmem(
                                base + cursor, end - cursor, needle, needleLength
                            ) else { break }
                            let position = UnsafeRawPointer(found) - UnsafeRawPointer(base)
                            while offset[nameIndex + 1] <= position { nameIndex += 1 }
                            cursor = offset[nameIndex + 1]

                            hits += 1
                            if hits & 0x0FFF == 0 && Task.isCancelled {
                                cancelled = true
                                return
                            }

                            let index = nameIndex
                            if index == 0 || !reach[index] { continue }
                            switch scope {
                            case .all:
                                break
                            case .folders:
                                if !isDir[index] { continue }
                            case .files:
                                if isDir[index] { continue }
                            }
                            if !secondary.isEmpty {
                                let start = offset[index]
                                let length = offset[index + 1] - 1 - start
                                var matchesAll = true
                                for token in secondary {
                                    if token.count > length || memmem(
                                        base + start, length, token, token.count
                                    ) == nil {
                                        matchesAll = false
                                        break
                                    }
                                }
                                if !matchesAll { continue }
                            }
                            let id = FileTree.NodeID(index)
                            if exclusions.contains(id, in: tree) { continue }
                            matched += 1
                            heap.offer(size: size[index], id: id)
                        }
                            }
                        }
                    }
                }
            }
        }
        return cancelled ? nil : ChunkResult(entries: heap.entries, matched: matched)
    }
}

private struct SearchHeap {
    struct Entry {
        let size: Int64
        let id: FileTree.NodeID
    }

    private(set) var entries: [Entry] = []
    private let tree: FileTree
    private let capacity: Int

    init(tree: FileTree, capacity: Int) {
        self.tree = tree
        self.capacity = capacity
        entries.reserveCapacity(capacity)
    }

    func precedes(_ lhs: Entry, _ rhs: Entry) -> Bool {
        if lhs.size != rhs.size { return lhs.size > rhs.size }
        let left = tree.name(of: lhs.id)
        let right = tree.name(of: rhs.id)
        if left != right { return left < right }
        return tree.path(of: lhs.id) < tree.path(of: rhs.id)
    }

    mutating func offer(size: Int64, id: FileTree.NodeID) {
        let candidate = Entry(size: size, id: id)
        if entries.count < capacity {
            entries.append(candidate)
            siftUp(from: entries.count - 1)
        } else if precedes(candidate, entries[0]) {
            entries[0] = candidate
            siftDown(from: 0)
        }
    }

    private mutating func siftUp(from index: Int) {
        var child = index
        while child > 0 {
            let parent = (child - 1) / 2
            guard precedes(entries[parent], entries[child]) else { break }
            entries.swapAt(child, parent)
            child = parent
        }
    }

    private mutating func siftDown(from index: Int) {
        var parent = index
        while true {
            let left = 2 * parent + 1
            let right = left + 1
            var worst = parent
            if left < entries.count && precedes(entries[worst], entries[left]) {
                worst = left
            }
            if right < entries.count && precedes(entries[worst], entries[right]) {
                worst = right
            }
            guard worst != parent else { return }
            entries.swapAt(parent, worst)
            parent = worst
        }
    }
}
