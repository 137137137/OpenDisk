import Foundation

struct PathIndex {
    private var entries: [String: Int] = [:]
    private var descendants: [String: Int] = [:]

    func contains(_ path: String) -> Bool { entries[path] != nil }

    func containsParent(of path: String) -> Bool {
        path.parentDirectories.contains { entries[$0] != nil }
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
    private(set) var list: [FileDisposal.Target] = []
    private(set) var changes = 0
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
    }

    @discardableResult
    mutating func removeLast() -> FileDisposal.Target {
        let target = list.removeLast()
        track(target, by: -1)
        return target
    }

    mutating func removeAll() {
        guard !list.isEmpty else { return }
        self = CollectedTargets(changes: changes + 1)
    }

    mutating func removeAll(where shouldRemove: (FileDisposal.Target) -> Bool) {
        var removed: [FileDisposal.Target] = []
        list.removeAll { target in
            guard shouldRemove(target) else { return false }
            removed.append(target)
            return true
        }
        for target in removed { track(target, by: -1) }
    }

    mutating func removeDescendants(of directory: String) -> [FileDisposal.Target] {
        guard paths.containsDescendant(of: directory) else { return [] }
        var removed: [FileDisposal.Target] = []
        list.removeAll { target in
            guard target.file.path.isInside(directory) else { return false }
            removed.append(target)
            return true
        }
        for target in removed { track(target, by: -1) }
        return removed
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
