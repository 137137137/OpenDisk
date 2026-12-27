import Foundation

struct PathIndex {
    private var entries: [String: Int] = [:]
    private var descendants: [String: Int] = [:]

    func contains(_ path: String) -> Bool { entries[path] != nil }

    func containsParent(of path: String) -> Bool {
        !entries.isEmpty && path.parentDirectories.contains { entries[$0] != nil }
    }

    func containsDescendant(of directory: String) -> Bool { descendants[directory] != nil }

    mutating func insert(_ path: String) { adjust(path, by: 1) }

    mutating func remove(_ path: String) { adjust(path, by: -1) }

    private mutating func adjust(_ path: String, by delta: Int) {
        Self.add(delta, to: path, in: &entries)
        for parent in path.parentDirectories { Self.add(delta, to: parent, in: &descendants) }
    }

    private static func add(_ delta: Int, to key: String, in counts: inout [String: Int]) {
        let count = (counts[key] ?? 0) + delta
        counts[key] = count > 0 ? count : nil
    }
}

struct CollectedTargets {
    enum Edit {
        case inserted(at: Int)
        case removed([(index: Int, target: FileDisposal.Target)])
    }

    private(set) var list: [FileDisposal.Target] = []
    private(set) var changes = 0
    private var journal: [Edit]?
    private var paths = PathIndex()
    private var directories = PathIndex()
    private var kept = PathIndex()

    func contains(path: String) -> Bool { paths.contains(path) }

    func containsParent(of path: String) -> Bool { paths.containsParent(of: path) }

    func containsDirectory(above path: String) -> Bool { directories.containsParent(of: path) }

    func containsDescendant(of directory: String) -> Bool { paths.containsDescendant(of: directory) }

    func keeps(_ file: CollectedFile) -> Bool {
        kept.contains(file.path) || (file.isDirectory && kept.containsDescendant(of: file.path))
    }

    mutating func append(_ target: FileDisposal.Target) {
        insert(target, at: list.count)
    }

    mutating func insert(_ target: FileDisposal.Target, at index: Int) {
        list.insert(target, at: index)
        track(target, by: 1)
        journal?.append(.inserted(at: index))
    }

    mutating func beginRecording() {
        journal = []
    }

    mutating func endRecording() -> [Edit] {
        defer { journal = nil }
        return journal ?? []
    }

    mutating func revert(_ edits: [Edit]) {
        for edit in edits.reversed() {
            switch edit {
            case .inserted(let index):
                track(list.remove(at: index), by: -1)
            case .removed(let removed):
                var restored: [FileDisposal.Target] = []
                restored.reserveCapacity(list.count + removed.count)
                var remaining = list[...]
                for (index, target) in removed {
                    let kept = remaining.prefix(index - restored.count)
                    restored.append(contentsOf: kept)
                    remaining = remaining.dropFirst(kept.count)
                    restored.append(target)
                    track(target, by: 1)
                }
                restored.append(contentsOf: remaining)
                list = restored
            }
        }
    }

    private mutating func removeTracked(where shouldRemove: (FileDisposal.Target) -> Bool) -> [FileDisposal.Target] {
        var removed: [(index: Int, target: FileDisposal.Target)] = []
        var index = 0
        list.removeAll { target in
            defer { index += 1 }
            guard shouldRemove(target) else { return false }
            removed.append((index, target))
            return true
        }
        for entry in removed { track(entry.target, by: -1) }
        if !removed.isEmpty { journal?.append(.removed(removed)) }
        return removed.map(\.target)
    }

    @discardableResult
    mutating func removeLast() -> FileDisposal.Target {
        let target = list.removeLast()
        track(target, by: -1)
        journal?.append(.removed([(list.count, target)]))
        return target
    }

    mutating func removeAll() {
        guard !list.isEmpty else { return }
        var cleared = CollectedTargets(changes: changes + 1)
        if var journal {
            journal.append(.removed(list.enumerated().map { ($0.offset, $0.element) }))
            cleared.journal = journal
        }
        self = cleared
    }

    mutating func removeAll(where shouldRemove: (FileDisposal.Target) -> Bool) {
        _ = removeTracked(where: shouldRemove)
    }

    mutating func removeDescendants(of directory: String) -> [FileDisposal.Target] {
        guard paths.containsDescendant(of: directory) else { return [] }
        return removeTracked { $0.file.path.isInside(directory) }
    }

    private init(changes: Int) { self.changes = changes }

    init() {}

    private mutating func track(_ target: FileDisposal.Target, by delta: Int) {
        changes += 1
        let path = target.file.path
        if delta > 0 {
            paths.insert(path)
            if target.file.isDirectory { directories.insert(path) }
            for protection in target.protections { kept.insert(protection.kept.path) }
        } else {
            paths.remove(path)
            if target.file.isDirectory { directories.remove(path) }
            for protection in target.protections { kept.remove(protection.kept.path) }
        }
    }
}
