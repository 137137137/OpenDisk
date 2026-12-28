import Darwin
import Foundation

enum DuplicateFinder {
    static let defaultMinimumSize: Int64 = 1_048_576
    static let sampleSize = 16_384
    static let estimateSamples = 16

    struct Candidate: Hashable, Sendable {
        let path: String
        let allocatedSize: Int64
    }

    static func candidates(
        in tree: FileTree, under node: FileTree.NodeID, minimumSize: Int64 = defaultMinimumSize
    ) -> [Candidate] {
        guard tree.isDirectory(node), !skipsContents(of: tree.path(of: node)) else { return [] }
        var result: [Candidate] = []
        var stack: [FileTree.NodeID] = [node]
        var visited = 0
        while let directory = stack.popLast(), visited <= tree.nodeCount {
            guard !Task.isCancelled else { return [] }
            visited += 1
            for child in tree.children(of: directory) {
                if child.isMultiple(of: 1024), Task.isCancelled { return [] }
                let name = tree.name(of: child)
                if name.hasPrefix(".") { continue }
                if tree.isDirectory(child) {
                    if tree.size(of: child) < minimumSize { continue }
                    if isPackage(name) { continue }
                    if skipsDirectory(at: tree.path(of: child)) { continue }
                    stack.append(child)
                } else {
                    let size = tree.allocatedSize(of: child)
                    if size >= minimumSize {
                        result.append(Candidate(path: tree.path(of: child), allocatedSize: size))
                    }
                }
            }
        }
        return result
    }

    /// Groups matching regular files after removing repeated hard links.
    ///
    /// Size and content samples narrow the candidates. Larger files require a full content
    /// hash before grouping. Callers must revalidate snapshots before acting on a match.
    static func findDuplicates(
        among candidates: [Candidate],
        onProgress: @escaping @Sendable (DuplicateSearchProgress) -> Void = { _ in }
    ) async throws -> [DuplicateGroup] {
        let sizeGroups = try sameSizeGroups(candidates)

        var progress = DuplicateSearchProgress()
        for group in sizeGroups {
            progress.filesToCompare += group.count
            for file in group {
                progress.bytesToRead += min(file.logicalSize, Int64(sampleSize * 2))
                if file.logicalSize > Int64(sampleSize * 2) {
                    progress.bytesToRead += file.logicalSize
                }
            }
        }
        let tracker = ProgressTracker(progress, onProgress: onProgress)
        tracker.report(force: true)

        var sampled: [[StatedFile]] = []
        for group in sizeGroups {
            sampled += try await split(group, tracker: tracker) { file in
                try sampleHash(of: file, tracker: tracker)
            }
        }

        tracker.setRemaining(sampled.reduce(0) { total, group in
            group[0].logicalSize > Int64(sampleSize * 2)
                ? total + group[0].logicalSize * Int64(group.count)
                : total
        })

        var confirmed: [[StatedFile]] = []
        for group in sampled {
            if group[0].logicalSize <= Int64(sampleSize * 2) {
                confirmed.append(group)
            } else {
                confirmed += try await split(group, tracker: tracker) { file in
                    try fullHash(of: file, tracker: tracker)
                }
            }
        }
        tracker.finish()

        try Task.checkCancellation()
        return try confirmed
            .compactMap(makeGroup)
            .filter { $0.reclaimableBytes > 0 }
            .sorted {
                $0.reclaimableBytes == $1.reclaimableBytes
                    ? $0.files[0].path < $1.files[0].path
                    : $0.reclaimableBytes > $1.reclaimableBytes
            }
    }

    static func estimateReclaimableBytes(among candidates: [Candidate]) async throws -> Int64 {
        let tracker = ProgressTracker(DuplicateSearchProgress(), onProgress: { _ in })
        var total: Int64 = 0
        for group in try sameSizeGroups(candidates) {
            for match in try await split(group, tracker: tracker, key: {
                try sampleHash(of: $0, samples: estimateSamples, tracker: tracker)
            }) {
                total += try makeGroup(match)?.reclaimableBytes ?? 0
            }
        }
        return total
    }

    private static func sameSizeGroups(_ candidates: [Candidate]) throws -> [[StatedFile]] {
        try Dictionary(grouping: uniqueRegularFiles(candidates), by: \.logicalSize).values.filter { $0.count > 1 }
    }

    struct StatedFile: Sendable {
        let path: String
        let allocatedSize: Int64
        let logicalSize: Int64
        let snapshot: FileSnapshot

        func matches(_ descriptor: Int32) -> Bool {
            var info = stat()
            return fstat(descriptor, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) == 0
                && FileSnapshot(path: path, info: info) == snapshot
        }
    }

    private static func uniqueRegularFiles(_ candidates: [Candidate]) throws -> [StatedFile] {
        var seen = Set<FileTree.HardLinkKey>()
        var result: [StatedFile] = []
        result.reserveCapacity(candidates.count)
        for (index, candidate) in candidates.enumerated() {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            var info = stat()
            guard lstat(candidate.path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0,
                  info.st_flags & UInt32(SF_DATALESS) == 0,
                  seen.insert(FileTree.HardLinkKey(device: info.st_dev, fileID: info.st_ino)).inserted
            else { continue }
            result.append(StatedFile(
                path: candidate.path,
                allocatedSize: Int64(info.st_blocks) * 512,
                logicalSize: Int64(info.st_size),
                snapshot: FileSnapshot(path: candidate.path, info: info)
            ))
        }
        return result
    }

    private static let maxConcurrentReads = 4

    private static func split(
        _ group: [StatedFile],
        tracker: ProgressTracker,
        key: @escaping @Sendable (StatedFile) throws -> Data?
    ) async throws -> [[StatedFile]] {
        var keyed: [(digest: Data, file: StatedFile)] = []
        try await withThrowingTaskGroup(of: (Data?, StatedFile).self) { tasks in
            var pending = group[...]
            for _ in 0..<maxConcurrentReads {
                guard let file = pending.popFirst() else { break }
                tasks.addTask { (try key(file), file) }
            }
            while let (digest, file) = try await tasks.next() {
                if let digest { keyed.append((digest, file)) }
                if let next = pending.popFirst() {
                    tasks.addTask { (try key(next), next) }
                }
            }
        }
        return Dictionary(grouping: keyed, by: { $0.digest })
            .values
            .filter { $0.count > 1 }
            .map { $0.map(\.file).sorted { $0.path < $1.path } }
    }

    private static func makeGroup(_ files: [StatedFile]) throws -> DuplicateGroup? {
        let members = try files.compactMap { file -> DuplicateFile? in
            try Task.checkCancellation()
            guard file.snapshot.isCurrent else { return nil }
            return DuplicateFile(
                path: file.path,
                allocatedSize: file.allocatedSize,
                clone: CloneInfo(path: file.path),
                snapshot: file.snapshot
            )
        }
        guard members.count > 1 else { return nil }
        return DuplicateGroup(id: members[0].path, logicalSize: files[0].logicalSize, files: members)
    }
}
