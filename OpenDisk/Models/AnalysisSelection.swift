/// Tracks selected filesystem paths separately from the row used for navigation.
///
/// A virtual row can receive focus without becoming a file selection. Resolve the
/// selection against the current listing before acting on it.
struct AnalysisSelection: Equatable {
    private(set) var paths: Set<String> = []
    private(set) var anchor: String?
    private var rangeOrigin: String?

    mutating func reset(focusing path: String? = nil) {
        rangeOrigin = nil
        anchor = path
        if let path, StorageLocation(id: path).filePath != nil {
            paths = [path]
        } else {
            paths = []
        }
    }

    mutating func select(_ item: FolderItem, in listing: AnalysisListing, extending: Bool, toggling: Bool) {
        if item.location.filePath != nil, extending, let origin = rangeOrigin ?? anchor,
           let start = listing.indices[origin], let end = listing.indices[item.path] {
            rangeOrigin = origin
            anchor = item.path
            paths = Set(listing.items[min(start, end)...max(start, end)].compactMap(\.location.filePath))
        } else if item.location.filePath != nil, toggling {
            rangeOrigin = nil
            if !paths.insert(item.path).inserted { paths.remove(item.path) }
            anchor = paths.isEmpty ? nil : item.path
        } else {
            reset(focusing: item.path)
        }
    }

    mutating func selectAll(in listing: AnalysisListing) {
        rangeOrigin = nil
        paths = Set(listing.items.compactMap(\.location.filePath))
        if let anchor, !paths.contains(anchor) { self.anchor = nil }
    }

    func focused(in listing: AnalysisListing) -> FolderItem? {
        if let anchor, let index = listing.indices[anchor],
           paths.contains(anchor) || [.purgeableSpace, .duplicateFiles].contains(listing.items[index].location) {
            return listing.items[index]
        }
        return paths.compactMap { listing.indices[$0] }.min().map { listing.items[$0] }
    }

    func files(in listing: AnalysisListing) -> [CollectedFile] {
        if paths.count > listing.items.count / 4 {
            return listing.items.compactMap { paths.contains($0.path) ? CollectedFile($0) : nil }
        }
        return paths.compactMap { listing.indices[$0] }.sorted().map { CollectedFile(listing.items[$0]) }
    }

    /// Moves focus in display order, skipping virtual rows when extending the selection.
    ///
    /// During a Shift selection, the origin stays fixed as the anchor moves. Reversing
    /// direction shrinks the range until the anchor crosses the origin.
    mutating func move(by offset: Int, extending: Bool, in listing: AnalysisListing) -> FolderItem? {
        let items = listing.items
        guard !items.isEmpty else { return nil }
        let current = anchor.flatMap { listing.indices[$0] }.map { items[$0] } ?? focused(in: listing)
        let index = current.flatMap { listing.indices[$0.path] } ?? (offset > 0 ? -1 : items.count)
        var destination = min(max(index + offset, 0), items.count - 1)
        if extending {
            while items[destination].location.filePath == nil {
                destination += offset > 0 ? 1 : -1
                guard items.indices.contains(destination) else { return current }
            }
            if rangeOrigin == nil { rangeOrigin = current?.location.filePath }
        }
        let next = items[destination]
        select(next, in: listing, extending: extending, toggling: false)
        return next
    }

    mutating func remove(_ files: [CollectedFile]) {
        rangeOrigin = nil
        paths.subtract(files.map(\.path))
        if paths.isEmpty || files.contains(where: { $0.path == anchor }) { anchor = nil }
    }

    func nextFocus(after files: [CollectedFile], in listing: AnalysisListing) -> String? {
        let removed = Set(files.map(\.path))
        guard let index = removed.compactMap({ listing.indices[$0] }).max() else { return nil }
        return listing.items[index...].first { !removed.contains($0.path) }?.path
            ?? listing.items[..<index].last { !removed.contains($0.path) }?.path
    }
}

@MainActor
final class SelectionFilesCache {
    private var selection: AnalysisSelection?
    private var request: AnalysisListing.Request?
    private var count = -1
    private var files: [CollectedFile] = []

    func files(for selection: AnalysisSelection, in listing: AnalysisListing) -> [CollectedFile] {
        if self.selection == selection, request == listing.request, count == listing.items.count {
            return files
        }
        self.selection = selection
        request = listing.request
        count = listing.items.count
        files = selection.files(in: listing)
        return files
    }
}
