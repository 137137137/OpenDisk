import Foundation

struct TreemapLayout: Equatable {
    struct Tile: Equatable, Identifiable {
        enum ID: Hashable {
            case entry(String)
            case remainder(String)
            case freeSpace
        }

        let id: ID
        let name: String
        let bytes: Int64
        let depth: Int
        let kind: ChartItem.Kind
        let branch: Int
        let variant: Int
        let expanded: Bool
        var frame: CGRect
        var isProtected = false
        var category = FileCategory.folder
        var destination: String?

        var isVisible: Bool { min(frame.width, frame.height) > 3 }

        var file: CollectedFile? {
            guard case .entry(let path) = id, kind != .synthetic,
                  StorageLocation(id: path).filePath != nil else { return nil }
            return CollectedFile(path: path, name: name, size: bytes, isDirectory: kind == .directory)
        }
    }

    private struct Entry {
        let id: Tile.ID
        let item: ChartItem?
        let bytes: Int64
        let name: String
        var branch: Int
    }

    enum Transition {
        case immediate, resize, dissolve
    }

    static let header: CGFloat = 22
    static let mergeFraction = 0.97
    private static let animatedTileLimit = 160
    private(set) var tiles: [Tile] = []
    private var cuts: [Int] = []
    let total: Double

    static let empty = TreemapLayout()

    private init() {
        total = 0
    }

    init(root: ChartItem, in size: CGSize, freeBytes: Int64? = nil, previous: Self = .empty) {
        let free = max(0, freeBytes ?? 0)
        total = Double(max(0, root.size)) + Double(free)
        guard total > 0, size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        var bounds = CGRect(origin: .zero, size: size)
        if free > 0 {
            let horizontal = size.width > size.height
            cuts.append(horizontal ? 1 : -1)
            let span = horizontal ? size.width : size.height
            let (space, used) = bounds.divided(
                atDistance: span * CGFloat(Double(free) / total), from: horizontal ? .maxXEdge : .maxYEdge
            )
            tiles.append(Tile(
                id: .freeSpace, name: StorageLocation.freeSpace.displayName, bytes: free,
                depth: 1, kind: .synthetic, branch: 0, variant: 0, expanded: false, frame: space
            ))
            bounds = used
        }
        if root.size > 0 && !bounds.isEmpty {
            layoutChildren(of: root, in: bounds, branch: 0, previous: previous)
        }
    }

    func tile(at point: CGPoint) -> Tile? {
        guard let tile = tiles.last(where: { $0.frame.contains(point) }), tile.isVisible else { return nil }
        return tile
    }

    func transition(from previous: Self, reduceMotion: Bool) -> Transition {
        guard !reduceMotion, !previous.tiles.isEmpty, !tiles.isEmpty else { return .immediate }
        guard canInterpolate(from: previous) else { return .dissolve }
        let changed = zip(tiles, previous.tiles).contains { a, b in
            abs(a.frame.width - b.frame.width) >= 0.5 || abs(a.frame.height - b.frame.height) >= 0.5
        }
        guard changed else { return .immediate }
        return tiles.count > Self.animatedTileLimit ? .dissolve : .resize
    }

    private func canInterpolate(from previous: Self) -> Bool {
        cuts == previous.cuts && tiles.elementsEqual(previous.tiles) {
            $0.id == $1.id && $0.depth == $1.depth && $0.expanded == $1.expanded
        }
    }

    func interpolated(from previous: Self, progress: CGFloat) -> Self {
        guard progress < 1, canInterpolate(from: previous) else { return self }
        var result = self
        let t = max(0, progress)
        for i in tiles.indices {
            let a = previous.tiles[i].frame
            let b = tiles[i].frame
            result.tiles[i].frame = CGRect(
                x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
                width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t
            )
        }
        return result
    }

    private mutating func layoutChildren(of parent: ChartItem, in bounds: CGRect, branch: Int, previous: Self = .empty) {
        var entries: [Entry] = []
        var remaining = parent.size
        for child in parent.children where child.size > 0 {
            entries.append(Entry(id: .entry(child.path), item: child, bytes: child.size, name: child.name, branch: branch))
            remaining -= child.size
        }
        if remaining > 0 {
            let remainder = Entry(
                id: .remainder(parent.path), item: nil, bytes: remaining,
                name: parent.hiddenCount > 0
                    ? String(localized: "Smaller items") + " (" + parent.hiddenCount.formatted() + ")"
                    : String(localized: "Smaller items"),
                branch: branch
            )
            let index = entries.firstIndex { $0.bytes < remaining } ?? entries.endIndex
            entries.insert(remainder, at: index)
        }
        if parent.depth == 0 { previous.assignBranchColors(to: &entries) }
        partition(entries[...], bytes: parent.size, bounds: bounds, depth: parent.depth + 1)
    }

    private func assignBranchColors(to entries: inout [Entry]) {
        var colors: [Tile.ID: Int] = [:]
        for tile in tiles where tile.depth == 1 && tile.kind != .synthetic {
            colors[tile.id] = tile.branch
        }
        let reserved = Set(entries.compactMap { colors[$0.id] })
        var next = 0
        for i in entries.indices where entries[i].item != nil {
            if let color = colors[entries[i].id] {
                entries[i].branch = color
            } else {
                while reserved.contains(next) { next += 1 }
                entries[i].branch = next
                next += 1
            }
        }
    }

    private mutating func partition(
        _ entries: ArraySlice<Entry>, bytes: Int64, bounds: CGRect, depth: Int
    ) {
        guard let first = entries.first, bytes > 0, !bounds.isEmpty else { return }
        if entries.count == 1 {
            let variant = entries.startIndex
            let color = first.branch
            let expanded = first.item?.children.isEmpty == false && bounds.width >= 64 && bounds.height >= 56
            var shown = first.item
            var name = first.name
            if expanded {
                while let current = shown, let largest = current.children.max(by: { $0.size < $1.size }),
                      largest.kind == .directory, !largest.children.isEmpty,
                      Double(largest.size) >= Double(current.size) * Self.mergeFraction {
                    name += " / " + largest.name
                    shown = largest
                }
            }
            tiles.append(Tile(
                id: first.id, name: name, bytes: first.bytes, depth: depth,
                kind: first.item?.kind ?? .synthetic, branch: color, variant: depth == 1 ? color : variant,
                expanded: expanded, frame: bounds,
                isProtected: first.item.map { $0.kind != .synthetic && ProtectedPaths.isProtected($0.path) } ?? false,
                category: first.item.map(FileCategory.dominant) ?? .folder,
                destination: shown?.path == first.item?.path ? nil : shown?.path
            ))
            if expanded, let item = shown {
                let inset = bounds.insetBy(dx: 4, dy: 4)
                let content = inset.divided(atDistance: Self.header - 4, from: .minYEdge).remainder
                layoutChildren(of: item, in: content, branch: color)
            }
            return
        }

        var split = entries.startIndex + 1
        var left = first.bytes
        while split < entries.endIndex - 1 {
            let next = left + entries[split].bytes
            if left >= bytes - next { break }
            left = next
            split += 1
        }
        let horizontal = bounds.width >= bounds.height
        cuts.append(horizontal ? split : -split)
        let span = horizontal ? bounds.width : bounds.height
        let (a, b) = bounds.divided(
            atDistance: span * CGFloat(left) / CGFloat(bytes), from: horizontal ? .minXEdge : .minYEdge
        )
        partition(entries[..<split], bytes: left, bounds: a, depth: depth)
        partition(entries[split...], bytes: bytes - left, bounds: b, depth: depth)
    }
}
