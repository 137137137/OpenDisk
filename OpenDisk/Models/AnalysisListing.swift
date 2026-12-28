import Foundation

/// Prepares visible rows and their path indices from directory, search or duplicate results.
///
/// Collected paths are filtered out. Duplicate groups remain visible only when they
/// still have multiple files and reclaimable space.
struct AnalysisListing: Sendable {
    enum Mode {
        case directory, search, duplicates

        @MainActor
        func version(in analyzer: DiskAnalyzer) -> Int {
            switch self {
            case .directory: analyzer.displayVersion
            case .search: analyzer.search.version
            case .duplicates: analyzer.duplicates.version
            }
        }
    }

    struct Request: Equatable {
        let path: String
        let mode: Mode
        let version: Int
        let sort: FileListSort
        let collected: Set<String>
        let metadataVersion: Int
        let showsKind: Bool
    }

    var request: Request?
    var items: [FolderItem] = []
    var groups: [DuplicateGroup] = []
    var urls: [URL] = []
    var kindLabels: Set<String> = []
    var maximumSize: Int64 = 0
    var indices: [String: Int] = [:]

    /// Checks whether these rows belong to the current location, mode and result version.
    ///
    /// Compare the full `request` before publishing asynchronous work. This check alone
    /// ignores changes to sorting, metadata, collected paths and column visibility.
    func matches(path: String, mode: Mode, version: Int) -> Bool {
        request?.path == path && request?.mode == mode && request?.version == version
    }

    static func prepare(
        request: Request, items: [FolderItem], groups: [DuplicateGroup],
        caches: [CollectedFile], metadata: [String: FileMetadata]
    ) throws -> AnalysisListing {
        var listing = AnalysisListing(request: request)
        switch request.mode {
        case .duplicates:
            for group in groups {
                try Task.checkCancellation()
                let files = group.files.filter { !request.collected.contains($0.path) }
                guard files.count > 1 else { continue }
                let visible = DuplicateGroup(id: group.id, logicalSize: group.logicalSize, files: files)
                if visible.reclaimableBytes > 0 {
                    listing.groups.append(visible)
                    listing.items.append(contentsOf: files.map(\.folderItem))
                }
            }
        case .directory, .search:
            if request.collected.isEmpty {
                listing.items = items
            } else {
                listing.items = try items.filter { item in
                    try Task.checkCancellation()
                    if item.location == .purgeableSpace {
                        return item.itemCount > caches.count
                            || !caches.allSatisfy { request.collected.contains($0.path) }
                    }
                    return !request.collected.contains(item.path)
                }
            }
            if request.mode == .directory && request.sort != FileListSort() {
                listing.items = try request.sort.sorted(listing.items) { metadata[$0] }
            }
        }
        for (index, item) in listing.items.enumerated() {
            if index.isMultiple(of: 1024) { try Task.checkCancellation() }
            listing.indices[item.path] = index
            listing.maximumSize = max(listing.maximumSize, item.size)
            if request.showsKind { listing.kindLabels.insert(FileKind.description(for: item)) }
            if let path = item.location.filePath {
                listing.urls.append(URL(fileURLWithPath: path, isDirectory: item.isDirectory))
            }
        }
        return listing
    }
}
