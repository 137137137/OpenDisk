import CryptoKit
import Darwin
import Foundation
import UniformTypeIdentifiers

struct DuplicateFile: Identifiable, Hashable, Sendable {
    let path: String
    let allocatedSize: Int64
    var clone: CloneInfo? = nil
    var snapshot: FileSnapshot? = nil

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var folderItem: FolderItem {
        FolderItem(name: name, path: path, size: allocatedSize, isDirectory: false, itemCount: 0)
    }
}

struct DuplicateGroup: Identifiable, Hashable, Sendable {
    let id: String
    let logicalSize: Int64
    let files: [DuplicateFile]

    var reclaimableBytes: Int64 {
        var storage: [Int64] = []
        var clusters: [UInt64: [DuplicateFile]] = [:]
        for file in files {
            if let clone = file.clone {
                clusters[clone.cloneID, default: []].append(file)
            } else {
                storage.append(file.allocatedSize)
            }
        }
        for cluster in clusters.values {
            storage.append(cluster.count > 1
                ? cluster.map(\.allocatedSize).max() ?? 0
                : cluster[0].clone?.privateSize ?? cluster[0].allocatedSize)
        }
        return storage.reduce(0, +) - (storage.max() ?? 0)
    }

    var sharesStorage: Bool { files.contains { $0.clone != nil } }
}

struct DuplicateSearchProgress: Equatable, Sendable {
    var filesToCompare = 0
    var bytesToRead: Int64 = 0
    var bytesRead: Int64 = 0

    var fraction: Double? {
        bytesToRead > 0 ? min(1, Double(bytesRead) / Double(bytesToRead)) : nil
    }
}

enum DuplicateFinder {
    static let defaultMinimumSize: Int64 = 1_048_576
    static let sampleSize = 16_384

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

    private static let skippedRoots: Set<String> = [
        "/System", "/Library", "/usr", "/bin", "/sbin", "/private", "/etc",
        "/var", "/tmp", "/cores", "/opt", "/dev", "/Applications", "/Volumes",
    ]

    static func skipsDirectory(at path: String) -> Bool {
        let path = withoutDataVolume(path)
        if skippedRoots.contains(path) { return true }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        return components.count == 3 && components[0] == "Users" && components[2] == "Library"
    }

    private static let searchableLibraryFolders: Set<String> = ["Mobile Documents", "CloudStorage"]

    private static let searchableRoots = ["/Volumes", "/tmp", "/var/folders", "/var/tmp"]

    private static func withoutDataVolume(_ path: String) -> String {
        let prefix = "/System/Volumes/Data"
        if path == prefix { return "/" }
        return path.hasPrefix(prefix + "/") ? String(path.dropFirst(prefix.count)) : path
    }

    static func skipsContents(of path: String) -> Bool {
        var path = withoutDataVolume(path)
        if path.hasPrefix("/private/") { path.removeFirst("/private".count) }
        let components = path.split(separator: "/").map(String.init)
        if components.contains(where: { $0.hasPrefix(".") || isPackage($0) }) { return true }
        if components.count >= 3, skipsDirectory(at: "/" + components.prefix(3).joined(separator: "/")) {
            return components.count == 3 || !searchableLibraryFolders.contains(components[3])
        }
        guard let root = components.first, skippedRoots.contains("/" + root) else { return false }
        return !searchableRoots.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    private static let packageExtensions = Mutex<[String: Bool]>([:])

    static func isPackage(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return false }
        if let known = packageExtensions.withLock({ $0[ext] }) { return known }
        let isPackage = UTType(filenameExtension: ext, conformingTo: .directory)?
            .conforms(to: .package) ?? false
        packageExtensions.withLock { $0[ext] = isPackage }
        return isPackage
    }

    /// Groups matching regular files after removing repeated hard links.
    ///
    /// Size and content samples narrow the candidates. Larger files require a full content
    /// hash before grouping. Callers must revalidate snapshots before acting on a match.
    static func findDuplicates(
        among candidates: [Candidate],
        onProgress: @escaping @Sendable (DuplicateSearchProgress) -> Void = { _ in }
    ) async throws -> [DuplicateGroup] {
        let files = try uniqueRegularFiles(candidates)
        let sizeGroups = Dictionary(grouping: files, by: \.logicalSize)
            .values.filter { $0.count > 1 }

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

    private static func sampleHash(of file: StatedFile, tracker: ProgressTracker) throws -> Data? {
        try withoutMaterializing { () -> Data? in
            try Task.checkCancellation()
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            guard file.matches(fd) else { return nil }
            var hasher = SHA256()
            let size = file.logicalSize
            let sample = sampleSize
            var buffer = [UInt8](repeating: 0, count: sample)
            var ranges: [(offset: Int64, length: Int)] = []
            if size <= Int64(sample * 2) {
                ranges.append((offset: 0, length: Int(size)))
            } else {
                ranges.append((offset: 0, length: sample))
                ranges.append((offset: size - Int64(sample), length: sample))
            }
            for range in ranges {
                try Task.checkCancellation()
                var done = 0
                while done < range.length {
                    let count = buffer.withUnsafeMutableBytes { bytes in
                        pread(fd, bytes.baseAddress, min(sample, range.length - done), range.offset + Int64(done))
                    }
                    guard count > 0 else { return nil }
                    hasher.update(data: buffer[0..<count])
                    done += count
                    tracker.add(Int64(count))
                }
            }
            guard file.matches(fd) else { return nil }
            return Data(hasher.finalize())
        }
    }

    private static let chunkSize = 1_048_576

    private static func fullHash(of file: StatedFile, tracker: ProgressTracker) throws -> Data? {
        try withoutMaterializing { () -> Data? in
            try Task.checkCancellation()
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            guard file.matches(fd) else { return nil }
            _ = fcntl(fd, F_NOCACHE, 1)
            var hasher = SHA256()
            var buffer = [UInt8](repeating: 0, count: chunkSize)
            var total: Int64 = 0
            while true {
                try Task.checkCancellation()
                let count = buffer.withUnsafeMutableBytes { bytes in
                    read(fd, bytes.baseAddress, chunkSize)
                }
                if count == 0 { break }
                guard count > 0 else { return nil }
                hasher.update(data: buffer[0..<count])
                total += Int64(count)
                tracker.add(Int64(count))
            }
            guard total == file.logicalSize else { return nil }
            guard file.matches(fd) else { return nil }
            return Data(hasher.finalize())
        }
    }

    private static func withoutMaterializing<T>(_ body: () throws -> T) rethrows -> T {
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        let changes = previous >= 0 && previous != IOPOL_MATERIALIZE_DATALESS_FILES_OFF
        if changes {
            setiopolicy_np(
                IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                IOPOL_MATERIALIZE_DATALESS_FILES_OFF
            )
        }
        defer {
            if changes {
                setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previous)
            }
        }
        return try body()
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

struct CloneInfo: Hashable, Sendable {
    let cloneID: UInt64
    let privateSize: Int64

    init(cloneID: UInt64, privateSize: Int64) {
        self.cloneID = cloneID
        self.privateSize = privateSize
    }

    init?(path: String) {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        let wanted = UInt32(ATTR_CMNEXT_PRIVATESIZE) | UInt32(ATTR_CMNEXT_CLONEID) | UInt32(ATTR_CMNEXT_EXT_FLAGS)
        request.forkattr = attrgroup_t(wanted)

        let bufferSize = 64
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        let options = UInt32(FSOPT_NOFOLLOW) | UInt32(FSOPT_ATTR_CMN_EXTENDED)
        guard getattrlist(path, &request, buffer, bufferSize, options) == 0 else { return nil }

        let length = Int(buffer.loadUnaligned(as: UInt32.self))
        let returnedFork = buffer.loadUnaligned(fromByteOffset: 20, as: UInt32.self)
        guard returnedFork & wanted == wanted, length >= 48 else { return nil }
        let flags = buffer.loadUnaligned(fromByteOffset: 40, as: UInt64.self)
        guard flags & UInt64(EF_MAY_SHARE_BLOCKS) != 0 else { return nil }
        self.init(
            cloneID: buffer.loadUnaligned(fromByteOffset: 32, as: UInt64.self),
            privateSize: max(0, buffer.loadUnaligned(fromByteOffset: 24, as: Int64.self))
        )
    }
}

private final class ProgressTracker: Sendable {
    private let state: Mutex<(progress: DuplicateSearchProgress, lastReport: UInt64)>
    private let onProgress: @Sendable (DuplicateSearchProgress) -> Void

    init(_ progress: DuplicateSearchProgress, onProgress: @escaping @Sendable (DuplicateSearchProgress) -> Void) {
        state = Mutex((progress, 0))
        self.onProgress = onProgress
    }

    func add(_ bytes: Int64) {
        state.withLock { $0.progress.bytesRead += bytes }
        report(force: false)
    }

    func setRemaining(_ bytes: Int64) {
        state.withLock { $0.progress.bytesToRead = $0.progress.bytesRead + bytes }
        report(force: true)
    }

    func report(force: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        let snapshot: DuplicateSearchProgress? = state.withLock {
            guard force || now &- $0.lastReport >= 100_000_000 else { return nil }
            $0.lastReport = now
            return $0.progress
        }
        if let snapshot { onProgress(snapshot) }
    }

    func finish() {
        state.withLock { $0.progress.bytesRead = $0.progress.bytesToRead }
        report(force: true)
    }
}
