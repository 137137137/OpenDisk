import CoreGraphics
import Foundation

/// Computes ring segments shared by drawing and hit testing.
///
/// Child angles are relative to the parent sweep. Segments below the minimum angle
/// are omitted from both rendering and selection.
enum RingsChartLayout {
    static let itemMinAngle = 0.03
    static let itemMinArc: CGFloat = 3.5
    static let continuedEdgeWidth: CGFloat = 2
    static let continuedEdgeGap: CGFloat = 3
    static let padding: CGFloat = 8
    static let startAngle = -Double.pi / 2
    private static let hueSpread = 0.22
    private static let centerShare: CGFloat = 0.3
    private static let ringWeights: [CGFloat] = [1, 0.9, 0.72, 0.52, 0.36]

    private struct Rings {
        let edges: [CGFloat]

        init(maxRadius: CGFloat) {
            let unit = maxRadius * (1 - centerShare) / ringWeights.reduce(0, +)
            edges = ringWeights.reduce(into: [0, maxRadius * centerShare]) { $0.append($0[$0.count - 1] + $1 * unit) }
        }

        func bounds(depth: Int) -> (inner: CGFloat, outer: CGFloat) {
            let index = min(max(depth, 0), edges.count - 2)
            return (edges[index], edges[index + 1])
        }
    }

    struct Segment: Equatable {
        let location: StorageLocation
        var path: String { location.id }
        let name: String
        let size: Int64
        let kind: ChartItem.Kind
        let depth: Int
        let fractionOfRoot: Double
        let hasHiddenChildren: Bool
        let startAngle: Double
        let sweep: Double
        let innerRadius: CGFloat
        let outerRadius: CGFloat
        let branch: Int
        var hueShift = 0.0
        var destination: String?
    }

    struct Layout: Equatable {
        let center: CGPoint
        let centerRadius: CGFloat
        let freeBytes: Int64?
        let segments: [Segment]

        func topLevel(of segment: Segment) -> Segment? {
            let middle = segment.startAngle + segment.sweep / 2
            return segments.first {
                $0.depth == 1 && middle >= $0.startAngle && middle < $0.startAngle + $0.sweep
            }
        }

        func segment(at point: CGPoint) -> Segment? {
            let dx = point.x - center.x
            let dy = point.y - center.y
            let radius = (dx * dx + dy * dy).squareRoot()
            guard let root = segments.first else { return nil }
            if radius <= root.outerRadius { return root }
            var angle = atan2(dy, dx)
            if angle < RingsChartLayout.startAngle { angle += 2 * .pi }
            return segments.first { segment in
                segment.depth > 0
                    && radius > segment.innerRadius && radius <= segment.outerRadius
                    && angle >= segment.startAngle
                    && angle < segment.startAngle + segment.sweep
            }
        }
    }

    static func layout(
        root: ChartItem, in size: CGSize, freeBytes: Int64? = nil, previous: Layout? = nil
    ) -> Layout {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let maxRadius = max(min(size.width, size.height) / 2 - padding, 1)
        let rings = Rings(maxRadius: maxRadius)

        let free = max(freeBytes ?? 0, 0)
        let total = Double(root.size) + Double(free)
        let usedSweep = free > 0 && total > 0
            ? 2 * .pi * Double(root.size) / total
            : 2 * .pi

        var segments: [Segment] = []
        appendSegments(
            of: root, depth: 0, startAngle: startAngle, sweep: usedSweep, hueShift: 0, branch: 0,
            branches: branchColors(for: root, previous: previous), rings: rings, into: &segments
        )
        if free > 0 {
            let ring = rings.bounds(depth: 1)
            segments.append(Segment(
                location: .freeSpace, name: StorageLocation.freeSpace.displayName,
                size: free, kind: .synthetic, depth: 1,
                fractionOfRoot: Double(free) / total,
                hasHiddenChildren: false,
                startAngle: startAngle + usedSweep, sweep: 2 * .pi - usedSweep,
                innerRadius: ring.inner, outerRadius: ring.outer,
                branch: 0
            ))
        }
        return Layout(
            center: center, centerRadius: rings.bounds(depth: 0).outer,
            freeBytes: free > 0 ? free : nil, segments: segments
        )
    }

    private static func branchColors(for root: ChartItem, previous: Layout?) -> [String: Int] {
        let visible = Set(root.children.map(\.path))
        var colors: [String: Int] = [:]
        for segment in previous?.segments ?? [] where segment.depth == 1 && visible.contains(segment.path) {
            colors[segment.path] = segment.branch
        }
        let reserved = Set(colors.values)
        var next = 0
        for child in root.children where colors[child.path] == nil {
            while reserved.contains(next) { next += 1 }
            colors[child.path] = next
            next += 1
        }
        return colors
    }

    private static func mergingSingleChildren(of item: ChartItem) -> (name: String, shown: ChartItem) {
        var (name, shown) = (item.name, item)
        while let largest = shown.children.max(by: { $0.size < $1.size }),
              largest.kind == .directory, !largest.children.isEmpty,
              Double(largest.size) >= Double(shown.size) * TreemapLayout.mergeFraction {
            name += " / " + largest.name
            shown = largest
        }
        return (name, shown)
    }

    private static func appendSegments(
        of item: ChartItem,
        depth: Int,
        startAngle: Double,
        sweep: Double,
        hueShift: Double,
        branch: Int,
        branches: [String: Int],
        rings: Rings,
        into segments: inout [Segment]
    ) {
        let ring = rings.bounds(depth: depth)
        let arc = CGFloat(sweep) * (ring.inner + ring.outer) / 2
        guard depth == 0 || (sweep >= itemMinAngle && arc >= itemMinArc) else { return }

        let (name, shown) = depth == 0 ? (item.name, item) : mergingSingleChildren(of: item)

        segments.append(Segment(
            location: StorageLocation(id: item.path), name: name, size: item.size,
            kind: item.kind, depth: depth,
            fractionOfRoot: item.fractionOfRoot,
            hasHiddenChildren: shown.hasHiddenChildren,
            startAngle: startAngle, sweep: sweep,
            innerRadius: ring.inner, outerRadius: ring.outer,
            branch: branch, hueShift: hueShift,
            destination: shown.path == item.path ? nil : shown.path
        ))

        let shownSweep = item.size > 0 ? sweep * Double(shown.size) / Double(item.size) : sweep
        for child in shown.children {
            let middle = (child.relStart + child.relSize / 2) / 100 - 0.5
            appendSegments(
                of: child,
                depth: depth + 1,
                startAngle: startAngle + shownSweep * child.relStart / 100,
                sweep: shownSweep * child.relSize / 100,
                hueShift: depth == 1 ? middle * hueSpread * sweep / (2 * .pi) : hueShift,
                branch: depth == 0 ? branches[child.path] ?? 0 : branch,
                branches: branches,
                rings: rings,
                into: &segments
            )
        }
    }
}
