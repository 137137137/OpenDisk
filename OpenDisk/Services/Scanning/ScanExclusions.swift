import Darwin
import Foundation

struct ScanExclusions: Sendable, Equatable {
    static let none = ScanExclusions(patterns: [])

    private static let dataVolumeMountPoint = "/System/Volumes/Data"

    let patterns: [String]
    private let names: Set<String>
    private let nameGlobs: [String]
    private let pathGlobs: [String]
    private let namesByParentDirectory: [String: Set<String>]

    var isEmpty: Bool { patterns.isEmpty }

    init(patterns raw: [String], home: String = UserHome.path) {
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
        pathGlobs = cleaned.filter { Self.isPath($0) && Self.isGlob($0) }

        var byParent: [String: Set<String>] = [:]
        for path in cleaned where Self.isPath(path) && !Self.isGlob(path) {
            guard path.hasPrefix("/"), let slash = path.lastIndex(of: "/") else { continue }
            let parent = slash == path.startIndex ? "/" : String(path[..<slash])
            byParent[parent, default: []].insert(String(path[path.index(after: slash)...]))
        }
        namesByParentDirectory = byParent
    }

    static func normalize(_ pattern: String, home: String = UserHome.path) -> String? {
        var value = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if value == "~" || value.hasPrefix("~/") {
            value = home + value.dropFirst()
        }
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        if value.hasPrefix(dataVolumeMountPoint + "/") {
            value = String(value.dropFirst(dataVolumeMountPoint.count))
        }
        guard value != "/", value.contains(where: { !"*?/".contains($0) }) else { return nil }
        return value
    }

    static func isPath(_ pattern: String) -> Bool { pattern.contains("/") }
    static func isGlob(_ pattern: String) -> Bool {
        pattern.contains { "*?[".contains($0) }
    }

    struct DirectoryMatcher {
        fileprivate let names: Set<String>
        fileprivate let nameGlobs: [String]
        fileprivate let pinnedNames: Set<String>
        fileprivate let pathGlobs: [String]
        fileprivate let pathPrefix: String

        func excludes(_ name: String) -> Bool {
            if names.contains(name) || pinnedNames.contains(name) { return true }
            for glob in nameGlobs where fnmatch(glob, name, 0) == 0 { return true }
            guard !pathGlobs.isEmpty else { return false }
            let full = pathPrefix + name
            for glob in pathGlobs where fnmatch(glob, full, FNM_PATHNAME) == 0 { return true }
            return false
        }
    }

    func matcher(forDirectory directoryPath: String) -> DirectoryMatcher {
        guard !namesByParentDirectory.isEmpty || !pathGlobs.isEmpty else {
            return DirectoryMatcher(
                names: names, nameGlobs: nameGlobs, pinnedNames: [], pathGlobs: [], pathPrefix: ""
            )
        }
        var directory = directoryPath
        if directory == Self.dataVolumeMountPoint {
            directory = "/"
        } else if directory.hasPrefix(Self.dataVolumeMountPoint + "/") {
            directory = String(directory.dropFirst(Self.dataVolumeMountPoint.count))
        }
        while directory.count > 1, directory.hasSuffix("/") { directory.removeLast() }
        return DirectoryMatcher(
            names: names, nameGlobs: nameGlobs,
            pinnedNames: namesByParentDirectory[directory] ?? [],
            pathGlobs: pathGlobs,
            pathPrefix: directory == "/" ? "/" : directory + "/"
        )
    }

    func excludes(name: String, inDirectory directoryPath: String) -> Bool {
        guard !isEmpty else { return false }
        return matcher(forDirectory: directoryPath).excludes(name)
    }

    var fingerprint: String { patterns.sorted().joined(separator: "\n") }

    static func stored(defaults: UserDefaults = .standard) -> ScanExclusions {
        ScanExclusions(patterns: defaults.stringArray(forKey: ScanExclusionStore.defaultsKey) ?? [])
    }
}

extension DirectoryContents {
    mutating func removeExcluded(inDirectory path: String, using exclusions: ScanExclusions) {
        guard !exclusions.isEmpty else { return }
        let matcher = exclusions.matcher(forDirectory: path)
        files.removeAll { matcher.excludes($0.name) }
        subdirectories.removeAll { matcher.excludes($0.name) }
        mountPointNames.removeAll { matcher.excludes($0) }
    }
}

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
        guard let normalized = ScanExclusions.normalize(pattern) else { return false }
        let canonical = Self.spellingOnDisk(of: normalized)
        guard !patterns.contains(canonical) else { return false }
        patterns.append(canonical)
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

    private static func spellingOnDisk(of pattern: String) -> String {
        guard pattern.hasPrefix("/"), !ScanExclusions.isGlob(pattern),
              let resolved = realpath(pattern, nil) else { return pattern }
        defer { free(resolved) }
        return ScanExclusions.normalize(String(cString: resolved)) ?? pattern
    }
}
