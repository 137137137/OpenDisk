import SwiftUI

struct TreemapView: View {
    let root: ChartItem
    let volumeName: String?
    let freeBytes: Int64?
    let onSelectDirectory: (String) -> Void
    let goBack: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
                    Button("Go up one level", systemImage: "chevron.up", action: goBack)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Go up one level")
                        .accessibilityIdentifier("treemap.up")
                }
                Text(verbatim: volumeName ?? root.name)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Text(ByteFormatter.formatFileSize(root.size))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText(value: Double(root.size)))
                    .animation(reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.2), value: root.size)
                    .fixedSize()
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
                    TreemapSurface(layout: visible, revision: revision, onSelectDirectory: onSelectDirectory)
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
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("analysis.treemap")
    }

    private func frame(at date: Date) -> TreemapLayout {
        guard let previous, !reduceMotion else { return layout }
        let t = min(1, max(0, date.timeIntervalSince(started) / Self.duration))
        return layout.interpolated(from: previous, progress: 1 - pow(1 - t, 3))
    }
}

private struct TreemapSurface: View {
    let layout: TreemapLayout
    let revision: Int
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
                style: TreemapDrawing.Style(collected: collector.pathSet)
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
            if let hovered, let pointer {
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
            case .ended:
                pointer = nil
                if hover?.chartPath != nil { hover?.chartPath = nil }
            }
        }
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
