import Darwin
import Foundation

struct FileDisposal: Sendable {
    enum Method: Sendable { case delete, trash }

    struct Target: Equatable, Sendable {
        let file: CollectedFile
        fileprivate let identity: FileSnapshot
        let preservedCopy: FileSnapshot?

        init(_ file: CollectedFile, matching expected: FileSnapshot? = nil, preserving copy: FileSnapshot? = nil) throws {
            guard let path = file.location.filePath, path.hasPrefix("/"), file.size >= 0,
                  !path.hasSuffix("/"), !path.contains("//"), !path.utf8.contains(0),
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
            else { throw Failure.invalid }
            self.file = file
            identity = try FileSnapshot(path: path)
            preservedCopy = copy
            guard identity.isDirectory == file.isDirectory,
                  expected == nil || identity == expected else { throw Failure.changed }
        }
    }

    enum Failure: LocalizedError {
        case changed, invalid

        var errorDescription: String? {
            switch self {
            case .changed: String(localized: "This item changed. Remove it and collect it again.")
            case .invalid: CocoaError(.fileWriteNoPermission).localizedDescription
            }
        }
    }

    typealias Operation = @Sendable (URL) throws -> Void
    var trash: Operation = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    var remove: Operation = { try FileManager.default.removeItem(at: $0) }

    #if compiler(>=6.2)
    @concurrent
    #endif
    func dispose(_ target: Target, using method: Method) async throws {
        try Task.checkCancellation()
        let file = target.file
        let url = URL(fileURLWithPath: file.path, isDirectory: file.isDirectory)
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        let resolved = parent.appendingPathComponent(url.lastPathComponent, isDirectory: file.isDirectory)
        guard !ProtectedPaths.isProtected(file.path), !ProtectedPaths.isProtected(resolved.path) else {
            throw Failure.invalid
        }
        guard target.preservedCopy?.isCurrent != false,
              try FileSnapshot(path: file.path) == target.identity else { throw Failure.changed }
        try Task.checkCancellation()
        switch method {
        case .delete: try remove(url)
        case .trash: try trash(url)
        }
    }
}
