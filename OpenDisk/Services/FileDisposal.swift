import Darwin
import Foundation

/// Revalidates a collected filesystem entry before moving it to Trash or removing it permanently.
struct FileDisposal: Sendable {
    enum Method: Sendable { case delete, trash }

    /// Both files must still match the snapshots taken during duplicate comparison.
    struct DuplicateProtection: Equatable, Sendable {
        let duplicate: FileSnapshot
        let kept: FileSnapshot
    }

    struct Target: Equatable, Sendable {
        let file: CollectedFile
        fileprivate let identity: FileSnapshot
        private(set) var protections: [DuplicateProtection]

        init(_ file: CollectedFile, protection: DuplicateProtection? = nil) throws {
            guard let path = file.location.filePath, file.size >= 0, Self.isCanonical(path)
            else { throw Failure.invalid }
            self.file = file
            identity = try FileSnapshot(path: path)
            protections = protection.map { [$0] } ?? []
            guard identity.isDirectory == file.isDirectory,
                  protection == nil || identity == protection?.duplicate else { throw Failure.changed }
        }

        /// Transfers all duplicate checks when a folder replaces a previously collected child.
        private static func isCanonical(_ path: String) -> Bool {
            let (slash, dot) = (UInt8(ascii: "/"), UInt8(ascii: "."))
            var component = -1
            var dots = 0
            var sawSlash = false
            for byte in path.utf8 {
                if byte == 0 { return false }
                if byte == slash {
                    if component == 0 && sawSlash { return false }
                    if component > 0 && component == dots && dots <= 2 { return false }
                    sawSlash = true
                    component = 0
                    dots = 0
                } else {
                    guard sawSlash else { return false }
                    component += 1
                    if byte == dot { dots += 1 }
                }
            }
            return component > 0 && !(component == dots && dots <= 2)
        }

        mutating func inheritProtections(from child: Target) {
            protections.append(contentsOf: child.protections)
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

    /// Checks the target, its resolved parent and any protected duplicates immediately before disposal.
    ///
    /// Validation and the path-based filesystem operation are separate. A concurrent change
    /// after validation can still affect the operation.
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
        for protection in target.protections {
            try Task.checkCancellation()
            guard protection.kept.isCurrent,
                  protection.duplicate == target.identity || protection.duplicate.isCurrent else {
                throw Failure.changed
            }
        }
        guard try FileSnapshot(path: file.path) == target.identity else { throw Failure.changed }
        try Task.checkCancellation()
        switch method {
        case .delete: try remove(url)
        case .trash: try trash(url)
        }
    }
}
