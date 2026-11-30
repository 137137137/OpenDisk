import Darwin
import Foundation

/// User-chosen items that scans skip. Excluded items are never read, never appear
/// in the tree, and never count toward any size.
///
/// A pattern containing `/` (or starting with `~`) matches a full path, for example
/// `/Users/me/VMs` or `~/Library/Caches`. Any other pattern matches an item name
/// anywhere, for example `node_modules` or `*.vmdk`. `*`, `?` and `[...]` work in both.
struct ScanExclusions: Sendable, Equatable {
    static let none = ScanExclusions(patterns: [])

    private static let dataVolumeMountPoint = "/System/Volumes/Data"

    let patterns: [String]
    private let names: Set<String>
    private let nameGlobs: [String]
    private let paths: Set<String>
    private let pathGlobs: [String]

    var isEmpty: Bool { patterns.isEmpty }

    init(patterns raw: [String], home: String = NSHomeDirectory()) {
        var seen = Set<String>()
        var cleaned: [String] = []
        for pattern in raw {
            guard let normalized = Self.normalize(pattern, home: home),
                  seen.insert(normalized).inserted else { continue }
            cleaned.append(normalized)
        }
        patterns = cleaned
        names = Set(cleaned.filter { !Self.isPath($0) && !Self.isGlob($0) })
        nameGlobs = cleaned.filter { !Self.isPath($0) && Self.isGlob($0) }
        paths = Set(cleaned.filter { Self.isPath($0) && !Self.isGlob($0) })
        pathGlobs = cleaned.filter { Self.isPath($0) && Self.isGlob($0) }
    }

    /// Trims, expands `~`, and drops a trailing slash. Returns nil for blank input.
    static func normalize(_ pattern: String, home: String = NSHomeDirectory()) -> String? {
        var value = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if value == "~" || value.hasPrefix("~/") {
            value = home + value.dropFirst()
        }
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        guard !value.isEmpty, value != "/" else { return nil }
        return value
    }

    private static func isPath(_ pattern: String) -> Bool { pattern.contains("/") }
    private static func isGlob(_ pattern: String) -> Bool {
        pattern.contains { "*?[".contains($0) }
    }

    /// Whether the item called `name` inside the directory at `directoryPath` is excluded.
    func excludes(name: String, inDirectory directoryPath: String) -> Bool {
        guard !isEmpty else { return false }
        if names.contains(name) { return true }
        for glob in nameGlobs where Self.fnmatch(glob, name) { return true }
        guard !paths.isEmpty || !pathGlobs.isEmpty else { return false }

        var directory = directoryPath
        if directory.hasPrefix(Self.dataVolumeMountPoint + "/") {
            directory = String(directory.dropFirst(Self.dataVolumeMountPoint.count))
        }
        let full = (directory.hasSuffix("/") ? directory : directory + "/") + name
        if paths.contains(full) { return true }
        for glob in pathGlobs where Self.fnmatch(glob, full, pathname: true) { return true }
        return false
    }

    private static func fnmatch(_ pattern: String, _ string: String, pathname: Bool = false) -> Bool {
        Darwin.fnmatch(pattern, string, pathname ? FNM_PATHNAME : 0) == 0
    }

    /// Stable text for the cache key, so a tree built under one set of exclusions is
    /// never reused under another.
    var fingerprint: String { patterns.sorted().joined(separator: "\n") }
}

extension DirectoryContents {
    mutating func removeExcluded(inDirectory path: String, using exclusions: ScanExclusions) {
        guard !exclusions.isEmpty else { return }
        files.removeAll { exclusions.excludes(name: $0.name, inDirectory: path) }
        subdirectoryNames.removeAll { exclusions.excludes(name: $0, inDirectory: path) }
        mountPointNames.removeAll { exclusions.excludes(name: $0, inDirectory: path) }
    }
}

/// The persisted exclusion list shown in Settings.
@MainActor
@Observable
final class ScanExclusionStore {
    static let shared = ScanExclusionStore()
    nonisolated static let defaultsKey = "scan_exclusions"

    private(set) var patterns: [String]

    private init() {
        patterns = ScanExclusions.stored().patterns
    }

    @discardableResult
    func add(_ pattern: String) -> Bool {
        guard let normalized = ScanExclusions.normalize(pattern),
              !patterns.contains(normalized) else { return false }
        patterns.append(normalized)
        save()
        return true
    }

    func remove(_ pattern: String) {
        patterns.removeAll { $0 == pattern }
        save()
    }

    private func save() {
        UserDefaults.standard.set(patterns, forKey: Self.defaultsKey)
    }
}

extension ScanExclusions {
    /// Reads the saved list. Safe to call from any thread.
    static func stored(defaults: UserDefaults = .standard) -> ScanExclusions {
        ScanExclusions(patterns: defaults.stringArray(forKey: ScanExclusionStore.defaultsKey) ?? [])
    }
}
