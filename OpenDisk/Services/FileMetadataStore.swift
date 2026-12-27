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
    func load(_ items: [FolderItem], includingLastOpenedDate: Bool) async {
        let current = version
        let existing = metadataByPath
        let withLastOpened = pathsWithLastOpenedDate
        guard let updated = try? await inBackground({
            var metadata = existing
            var dates = withLastOpened
            var changed = false
            for item in items {
                try Task.checkCancellation()
                guard let path = item.location.filePath,
                      metadata[path] == nil || (includingLastOpenedDate && !dates.contains(path)),
                      let value = FileMetadata.read(atPath: path, includingLastOpenedDate: includingLastOpenedDate)
                else { continue }
                metadata[path] = value
                if includingLastOpenedDate { dates.insert(path) }
                changed = true
            }
            return (metadata: metadata, dates: dates, changed: changed)
        }), !Task.isCancelled, current == version, updated.changed else { return }
        metadataByPath = updated.metadata
        pathsWithLastOpenedDate = updated.dates
        version &+= 1
    }
}
