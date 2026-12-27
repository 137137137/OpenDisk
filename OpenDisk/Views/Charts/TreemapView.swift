import SwiftUI

struct TreemapView: View {
    let root: ChartItem
    let volumeName: String?
    var parentName: String?
    let freeBytes: Int64?
    let onSelectDirectory: (String) -> Void
    let goBack: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @AppStorage(TreemapColoring.defaultsKey) private var coloring = TreemapColoring.folder
    @State private var layout = TreemapLayout.empty
    @State private var previous: TreemapLayout?
    @State private var started = Date.distantPast
    @State private var revision = 0
    @State private var lastSize = CGSize.zero

    private static let duration = 0.24

    private struct Input: Equatable {
        let root: ChartItem
        let freeBytes: Int64?
        let reduceMotion: Bool
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                if volumeName == nil {
                    Button(action: goBack) {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.up")
                            if let parentName {
                                Text(verbatim: parentName)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .layoutPriority(2)
                    .help("Go up one level")
                    .accessibilityLabel("Go up one level")
                    .accessibilityIdentifier("treemap.up")
                }
                TreemapTitle(name: volumeName ?? root.name, hasParent: volumeName == nil && parentName != nil)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                TreemapSize(bytes: root.size)
            }
            .padding(.horizontal, 4)
            GeometryReader { proxy in
                let size = proxy.size
                let input = Input(root: root, freeBytes: freeBytes, reduceMotion: reduceMotion)
                let resized = size != lastSize
                TimelineView(.animation(minimumInterval: 1.0 / 60, paused: previous == nil || resized)) { tick in
                    let visible = resized
                        ? TreemapLayout(root: root, in: size, freeBytes: freeBytes, previous: layout)
                        : frame(at: tick.date)
                    TreemapSurface(
                        layout: visible, revision: revision, colorsByKind: coloring == .kind, rootPath: root.path,
                        onSelectDirectory: onSelectDirectory
                    )
                }
                .clipped()
                .task(id: input) {
                    let next = TreemapLayout(root: root, in: size, freeBytes: freeBytes, previous: layout)
                    let now = Date()
                    let current = frame(at: now)
                    let transition = next.transition(from: current, reduceMotion: reduceMotion || resized)
                    previous = nil
                    lastSize = size
                    switch transition {
                    case .immediate:
                        layout = next
                    case .resize:
                        layout = next
                        previous = current
                        started = now
                        try? await Task.sleep(for: .seconds(Self.duration))
                        if !Task.isCancelled { previous = nil }
                    case .dissolve:
                        withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.18)) {
                            revision &+= 1
                            layout = next
                        }
                    }
                }
            }
            if coloring == .kind {
                legend
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("analysis.treemap")
    }

    private var legend: some View {
        let shown = Set(layout.tiles.lazy.filter { $0.isVisible && !$0.expanded && $0.kind != .synthetic }.map(\.category))
        return LegendFlow(spacing: 10, lineSpacing: 4) {
            ForEach(FileCategory.allCases.filter(shown.contains), id: \.rawValue) { category in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(Color(cgColor: TreemapDrawing.legendColor(for: category, dark: scheme == .dark)))
                        .frame(width: 9, height: 9)
                    Text(verbatim: category.name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .accessibilityIdentifier("treemap.legend")
    }

    private func frame(at date: Date) -> TreemapLayout {
        guard let previous, !reduceMotion else { return layout }
        let t = min(1, max(0, date.timeIntervalSince(started) / Self.duration))
        return layout.interpolated(from: previous, progress: 1 - pow(1 - t, 3))
    }
}

private struct TreemapTitle: View {
    let name: String
    let hasParent: Bool

    @Environment(ChartHover.self) private var hover: ChartHover?
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        let trail = hover?.chartDetail?.trail ?? []
        HStack(spacing: 0) {
            Text(current)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(2)
                .accessibilityIdentifier("treemap.title")
            if !trail.isEmpty {
                Text(path(trail))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .accessibilityIdentifier("treemap.hoverTrail")
            }
        }
    }

    private var mark: String { direction == .rightToLeft ? "\u{2039} " : "\u{203A} " }

    private func separator(_ text: String) -> AttributedString {
        var separator = AttributedString(text)
        separator.foregroundColor = Color.secondary.opacity(0.6)
        return separator
    }

    private var current: AttributedString {
        var current = AttributedString(name)
        current.font = .body.weight(.semibold)
        return hasParent ? separator(mark) + current : current
    }

    private func path(_ trail: [String]) -> AttributedString {
        var result = AttributedString()
        for (index, part) in trail.enumerated() {
            var piece = AttributedString(part)
            if index < trail.count - 1 { piece.foregroundColor = .secondary }
            result += separator(" " + mark) + piece
        }
        return result
    }
}

private struct TreemapSize: View {
    let bytes: Int64

    @Environment(ChartHover.self) private var hover: ChartHover?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let detail = hover?.chartDetail {
            let percent = String(format: "%.1f", detail.fraction * 100)
            Text("\(ByteFormatter.formatFileSize(detail.bytes)) · \(percent)%")
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize()
        } else {
            Text(ByteFormatter.formatFileSize(bytes))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(bytes)))
                .animation(reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.2), value: bytes)
                .fixedSize()
        }
    }
}

private struct LegendFlow: Layout {
    let spacing: CGFloat
    let lineSpacing: CGFloat

    private func place(_ subviews: Subviews, width: CGFloat) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (points, CGSize(width: widest, height: y + lineHeight))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        place(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let points = place(subviews, width: bounds.width).points
        for (subview, point) in zip(subviews, points) {
            subview.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }
}

private struct TreemapSurface: View {
    let layout: TreemapLayout
    let revision: Int
    let colorsByKind: Bool
    let rootPath: String
    let onSelectDirectory: (String) -> Void

    @Environment(ChartHover.self) private var hover: ChartHover?

    @Environment(Collector.self) private var collector
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pointer: CGPoint?

    var body: some View {
        let highContrast = contrast == .increased
        let hovered = pointer.flatMap { layout.tile(at: $0) }
        let linked = hovered == nil ? hover?.listPath.flatMap { path in
            layout.tiles.first { $0.depth == 1 && $0.id == .entry(path) && $0.isVisible }
        } : nil
        ZStack {
            TreemapCanvas(
                layout: layout, dark: scheme == .dark, highContrast: highContrast,
                style: TreemapDrawing.Style(colorsByKind: colorsByKind, collected: collector.pathSet)
            )
                .equatable()
                .id(revision)
                .transition(.opacity)
            if let hovered {
                Path(TreemapDrawing.path(for: hovered))
                    .fill(.white.opacity(scheme == .dark ? 0.04 : 0.12))
                    .stroke(.primary.opacity(highContrast ? 1 : 0.75), lineWidth: 2)
                    .id(hovered.id)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
            if let linked {
                Path(TreemapDrawing.path(for: linked))
                    .stroke(.primary.opacity(highContrast ? 1 : 0.75), lineWidth: 2)
                    .allowsHitTesting(false)
            }
            if let hovered, let pointer, !TreemapDrawing.showsFullLabel(hovered) {
                Canvas { context, size in
                    ChartTipRenderer.draw(
                        name: hovered.name, size: hovered.bytes,
                        fractionOfRoot: Double(hovered.bytes) / layout.total,
                        near: pointer, highContrast: highContrast, in: &context, bounds: size
                    )
                }
                .allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.1), value: hovered?.id)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                pointer = point
                let top = layout.tiles.first { $0.depth == 1 && $0.frame.contains(point) }
                var path: String?
                if let top, top.kind != .synthetic, case .entry(let entry) = top.id { path = entry }
                if hover?.chartPath != path { hover?.chartPath = path }
                let detail = layout.tile(at: point).map {
                    ChartHover.Detail(trail: trail(to: $0), bytes: $0.bytes, fraction: Double($0.bytes) / layout.total)
                }
                if hover?.chartDetail != detail { hover?.chartDetail = detail }
            case .ended:
                pointer = nil
                clearHover()
            }
        }
        .onDisappear(perform: clearHover)
        .simultaneousGesture(SpatialTapGesture().onEnded { value in
            guard let tile = layout.tile(at: value.location), let file = tile.file, file.isDirectory else { return }
            onSelectDirectory(tile.destination ?? file.path)
        })
        .fileDrag { point in
            guard let tile = layout.tile(at: point), !tile.isProtected else { return [] }
            return tile.file.map { [$0] } ?? []
        }
        .contextMenu {
            if let file = hovered?.file {
                FileActionsMenu(file: file, collector: collector)
            }
        }
        .accessibilityLabel("Treemap")
        .accessibilityChildren {
            ForEach(layout.tiles.filter { $0.depth == 1 }) { tile in
                Color.clear
                    .accessibilityElement()
                    .accessibilityLabel(Text(verbatim: tile.name))
                    .accessibilityValue(ByteFormatter.formatFileSize(tile.bytes))
                    .accessibilityAddTraits(tile.kind == .directory ? .isButton : [])
                    .accessibilityAction {
                        if let file = tile.file, file.isDirectory { onSelectDirectory(file.path) }
                    }
            }
        }
    }

    private func clearHover() {
        if hover?.chartPath != nil { hover?.chartPath = nil }
        if hover?.chartDetail != nil { hover?.chartDetail = nil }
    }

    private func trail(to tile: TreemapLayout.Tile) -> [String] {
        func parts(_ path: String) -> [String] {
            guard path.hasPrefix(rootPath) else { return [] }
            return path.dropFirst(rootPath.count).split(separator: "/").map(String.init)
        }
        switch tile.id {
        case .entry(let path):
            guard tile.kind != .synthetic else { return [tile.name] }
            return parts(tile.destination ?? path)
        case .remainder(let parent):
            return parts(parent) + [tile.name]
        case .freeSpace:
            return [tile.name]
        }
    }
}

private struct TreemapCanvas: View, Equatable {
    let layout: TreemapLayout
    let dark: Bool
    let highContrast: Bool
    let style: TreemapDrawing.Style

    var body: some View {
        Canvas { context, _ in
            context.withCGContext {
                TreemapDrawing.draw(layout, in: $0, dark: dark, highContrast: highContrast, style: style)
            }
        }
    }
}
