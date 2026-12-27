struct AnalysisSelection: Equatable {
    private(set) var paths: Set<String> = []
    private(set) var anchor: String?

    mutating func reset(focusing path: String? = nil) {
        anchor = path
        if let path, StorageLocation(id: path).filePath != nil {
            paths = [path]
        } else {
            paths = []
        }
    }

    mutating func select(_ item: FolderItem, in listing: AnalysisListing, extending: Bool, toggling: Bool) {
        if item.location.filePath != nil, extending, let anchor,
           let start = listing.indices[anchor], let end = listing.indices[item.path] {
            paths = Set(listing.items[min(start, end)...max(start, end)].compactMap(\.location.filePath))
        } else if item.location.filePath != nil, toggling {
            if !paths.insert(item.path).inserted { paths.remove(item.path) }
            anchor = paths.isEmpty ? nil : item.path
        } else {
            reset(focusing: item.path)
        }
    }

    mutating func selectAll(in listing: AnalysisListing) {
        paths = Set(listing.items.compactMap(\.location.filePath))
        if let anchor, !paths.contains(anchor) { self.anchor = nil }
    }

    func focused(in listing: AnalysisListing) -> FolderItem? {
        if let anchor, let index = listing.indices[anchor],
           paths.contains(anchor) || listing.items[index].location == .purgeableSpace {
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

    mutating func move(by offset: Int, extending: Bool, in listing: AnalysisListing) -> FolderItem? {
        let items = listing.items
        guard !items.isEmpty else { return nil }
        let current = anchor.flatMap { listing.indices[$0] }.map { items[$0] } ?? focused(in: listing)
        let index = current.flatMap { listing.indices[$0.path] } ?? (offset > 0 ? -1 : items.count)
        let next = items[min(max(index + offset, 0), items.count - 1)]
        if extending, let path = next.location.filePath {
            paths.insert(path)
            if let previous = current?.location.filePath { paths.insert(previous) }
            anchor = path
        } else {
            reset(focusing: next.path)
        }
        return next
    }

    mutating func remove(_ files: [CollectedFile]) {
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
