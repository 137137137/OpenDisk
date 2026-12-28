import AppKit
import Darwin
import Foundation

struct TrashBin: Sendable {
    struct Contents: Equatable, Sendable {
        let paths: [String]
        let bytes: Int64
    }

    struct Outcome: Sendable {
        let removedBytes: Int64
        let removedCount: Int
        let failures: [Collector.Failure]
    }

    let directories: [String]
    var remove: FileDisposal.Operation = { try FileManager.default.removeItem(at: $0) }

    static let homeDirectory = UserHome.path + "/.Trash"

    static func forScan(of rootPath: String) -> TrashBin {
        var directories = [homeDirectory]
        let components = rootPath.split(separator: "/")
        if components.count > 1, components[0] == "Volumes" {
            directories.append("/Volumes/\(components[1])/.Trashes/\(getuid())")
        }
        return TrashBin(directories: directories)
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    func hasReadableItems() async -> Bool { itemPaths()?.isEmpty == false }

    #if compiler(>=6.2)
    @concurrent
    #endif
    func contents() async -> Contents? {
        guard let paths = itemPaths(), !paths.isEmpty else { return nil }
        let sizes = await RelatedFiles.measure(paths)
        return Contents(paths: paths, bytes: sizes.values.reduce(0, +))
    }

    private func itemPaths() -> [String]? {
        var paths: [String] = []
        for directory in directories {
            guard Self.isOwnDirectory(directory) else { continue }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
                if directory == directories.first { return nil }
                continue
            }
            paths += names.filter { $0 != ".DS_Store" }.map { directory + "/" + $0 }
        }
        return paths
    }

    private static func isOwnDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    func empty(_ contents: Contents) async -> Outcome {
        let allowed = Set(directories.filter(Self.isOwnDirectory))
        var removedBytes: Int64 = 0
        var removedCount = 0
        var failures: [Collector.Failure] = []
        for path in contents.paths {
            let url = URL(fileURLWithPath: path)
            guard allowed.contains(url.deletingLastPathComponent().path) else {
                failures.append(.init(path: path, error: FileDisposal.Failure.invalid.localizedDescription))
                continue
            }
            let bytes = await RelatedFiles.measure([path])[path] ?? 0
            do {
                try remove(url)
                removedBytes += bytes
                removedCount += 1
            } catch CocoaError.fileNoSuchFile {
                continue
            } catch {
                failures.append(.init(path: path, error: error.localizedDescription))
            }
        }
        return Outcome(removedBytes: removedBytes, removedCount: removedCount, failures: failures)
    }

    @MainActor
    static func openInFinder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: homeDirectory, isDirectory: true))
    }
}
