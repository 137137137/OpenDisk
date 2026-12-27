import Foundation
import Observation

@MainActor
@Observable
final class FileMetadataStore {
    private(set) var version = 0
    private(set) var metadataByPath: [String: FileMetadata] = [:]
    private var pathsWithLastOpenedDate = Set<String>()

    func metadata(for path: String) -> FileMetadata? {
        metadataByPath[path]
    }

    func removeAll() {
        version &+= 1
        metadataByPath.removeAll()
        pathsWithLastOpenedDate.removeAll()
    }

    /// Loads missing metadata for real file paths, fetching last-opened dates only on request.
    ///
    /// A later request for dates can refresh a cached entry. Clearing the store or publishing
    /// another batch changes the version and invalidates any outstanding reads.
    private static let firstBatch = 200
    private static let largestBatch = 5_000

    func load(_ items: [FolderItem], includingLastOpenedDate: Bool, publishingProgressively: Bool) async {
        let current = version
        let existing = metadataByPath
        let withLastOpened = pathsWithLastOpenedDate
        let pending = items.compactMap(\.location.filePath).filter {
            existing[$0] == nil || (includingLastOpenedDate && !withLastOpened.contains($0))
        }
        guard !pending.isEmpty else { return }
        var batchSize = publishingProgressively ? Self.firstBatch : pending.count
        var start = 0
        var revision = current
        while start < pending.count {
            let batch = Array(pending[start..<min(start + batchSize, pending.count)])
            start += batch.count
            batchSize = min(batchSize * 2, Self.largestBatch)
            guard let loaded = try? await inBackground({
                var metadata: [String: FileMetadata] = [:]
                for path in batch {
                    try Task.checkCancellation()
                    metadata[path] = FileMetadata.read(atPath: path, includingLastOpenedDate: includingLastOpenedDate)
                }
                return metadata
            }), !Task.isCancelled, revision == version else { return }
            guard !loaded.isEmpty else { continue }
            metadataByPath.merge(loaded) { $1 }
            if includingLastOpenedDate { pathsWithLastOpenedDate.formUnion(loaded.keys) }
            version &+= 1
            revision = version
        }
    }
}
