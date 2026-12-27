import Foundation

/// Describes a chart segment and its visible descendants.
///
/// `relStart` and `relSize` are percentages of the parent sweep. `fractionOfRoot`
/// is a share of the entire chart on a scale from zero to one.
struct ChartItem: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case file
        case directory
        case synthetic
    }

    var id: String { path }

    let name: String
    let path: String
    let size: Int64
    let depth: Int
    let relStart: Double
    let relSize: Double
    let fractionOfRoot: Double
    let kind: Kind
    let hasHiddenChildren: Bool
    let children: [ChartItem]
    var hiddenCount = 0

    static let maxDepth = 5
    static let minVisibleFraction = 0.0015

    /// Builds a depth-limited chart from a subtree with rolled-up directory sizes.
    ///
    /// Small children below `minVisibleFraction` still contribute to their parent's size.
    /// `hasHiddenChildren` marks branches cut off by the depth limit only.
    static func build(
        from tree: FileTree,
        at node: FileTree.NodeID,
        name: String,
        path: String
    ) throws -> ChartItem {
        try buildItem(
            tree: tree, node: node, name: name, path: path,
            depth: 0, relStart: 0, relSize: 100, fractionOfRoot: 1
        )
    }

    private static func buildItem(
        tree: FileTree,
        node: FileTree.NodeID,
        name: String,
        path: String,
        depth: Int,
        relStart: Double,
        relSize: Double,
        fractionOfRoot: Double
    ) throws -> ChartItem {
        try Task.checkCancellation()
        let isDirectory = tree.isDirectory(node)
        let totalSize = tree.size(of: node)
        let parentSize = max(totalSize, 1)
        let hasChildren = isDirectory && tree.hasChildren(node)
        var children: [ChartItem] = []
        var cursor = 0.0

        if hasChildren && depth < maxDepth {
            let prefix = path.directoryPrefix
            let smallestVisible = max(
                Int64((minVisibleFraction / fractionOfRoot * Double(parentSize)).rounded(.down)), 1
            )
            let visibleIDs = try tree.sortedChildrenForDisplay(of: node) {
                tree.size(of: $0) >= smallestVisible
            }
            for child in visibleIDs {
                let childSize = tree.size(of: child)
                guard childSize > 0 else { break }
                let share = Double(childSize) / Double(parentSize) * 100
                let childFraction = fractionOfRoot * share / 100
                guard childFraction >= minVisibleFraction else { break }
                let childName = tree.name(of: child)
                children.append(try buildItem(
                    tree: tree, node: child, name: childName,
                    path: prefix + childName,
                    depth: depth + 1, relStart: cursor, relSize: share,
                    fractionOfRoot: childFraction
                ))
                cursor += share
            }
        }

        return ChartItem(
            name: name, path: path, size: totalSize,
            depth: depth, relStart: relStart, relSize: relSize,
            fractionOfRoot: fractionOfRoot,
            kind: isDirectory ? .directory : .file,
            hasHiddenChildren: hasChildren && depth >= maxDepth,
            children: children,
            hiddenCount: children.isEmpty ? 0 : max(0, tree.childCount(of: node) - children.count)
        )
    }
}
