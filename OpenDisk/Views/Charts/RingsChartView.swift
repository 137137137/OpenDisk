import SwiftUI

struct RingsChartView: View {
    let root: ChartItem
    var volumeName: String? = nil
    var freeBytes: Int64? = nil
    var canGoUp = true
    let onSelectDirectory: (String) -> Void
    let onSelectCenter: () -> Void

    @Environment(CollectorDrag.self) private var drag
    @Environment(Collector.self) private var collector
    @Environment(ChartHover.self) private var hover: ChartHover?
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    @State private var layout: RingsChartLayout.Layout?
    @State private var hoveredPath: String?
    @State private var layoutSide: CGFloat = 0
    @State private var resizeTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height).rounded(.down)
            let renderSide = layoutSide > 0 ? layoutSide : side
            let scale = renderSide > 0 ? side / renderSide : 1
            ZStack {
                if let layout {
                    RingsStaticLayer(layout: layout, style: drawingStyle)
                        .equatable()
                    RingsCenterLabel(
                        content: centerContent(for: layout), radius: layout.centerRadius,
                        canGoUp: canGoUp, highlighted: hoveredPath == root.path
                    )
                    ChartHighlight(
                        hovered: hoveredSegment(in: layout).map { highlightTarget($0, in: layout) },
                        linked: linkedSegment(in: layout).map { highlightTarget($0, in: layout) }
                    )
                }
            }
            .frame(width: renderSide, height: renderSide)
            .scaleEffect(scale)
            .frame(width: side, height: side)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let point = CGPoint(x: location.x / scale, y: location.y / scale)
                    updateHover(layout?.segment(at: point))
                case .ended:
                    updateHover(nil)
                }
            }
            .onDisappear { updateHover(nil) }
            .simultaneousGesture(
                SpatialTapGesture().onEnded { value in
                    let point = CGPoint(x: value.location.x / scale, y: value.location.y / scale)
                    guard let segment = layout?.segment(at: point) else { return }
                    if segment.depth == 0 {
                        onSelectCenter()
                    } else if segment.kind == .directory {
                        onSelectDirectory(segment.destination ?? segment.path)
                    }
                }
            )
            .fileDrag { location in
                let point = CGPoint(x: location.x / scale, y: location.y / scale)
                return draggableSegment(at: point).map { [collectedFile(for: $0)] } ?? []
            } onBegin: { files in
                drag.flagDraggedProtected(protectedReason(for: files))
            } onEnd: { _ in
                drag.flagDraggedProtected(nil)
            }
            .contextMenu {
                if let segment = draggableSegment {
                    FileActionsMenu(file: collectedFile(for: segment), collector: collector)
                }
            }
            .accessibilityLabel(chartAccessibilityLabel)
            .accessibilityChildren {
                accessibilitySegmentList
            }
            .onChange(of: root, initial: true) {
                relayout(side: side)
            }
            .onChange(of: freeBytes) {
                relayout(side: renderSide)
            }
            .onChange(of: side) { _, newSide in
                resizeTask?.cancel()
                resizeTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    guard !Task.isCancelled else { return }
                    relayout(side: newSide)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    private func relayout(side: CGFloat) {
        guard side > 0 else { return }
        layoutSide = side
        layout = RingsChartLayout.layout(
            root: root, in: CGSize(width: side, height: side), freeBytes: freeBytes, previous: layout
        )
    }

    private var drawingStyle: RingsDrawing.Style {
        .init(dark: scheme == .dark, highContrast: contrast == .increased)
    }

    private var title: String { volumeName ?? root.name }

    private func updateHover(_ segment: RingsChartLayout.Segment?) {
        if hoveredPath != segment?.path { hoveredPath = segment?.path }
        let top = segment.flatMap { $0.depth > 0 ? layout?.topLevel(of: $0) : nil }
        let path = top?.kind == .synthetic ? nil : top?.path
        if hover?.chartPath != path { hover?.chartPath = path }
    }

    private func highlightTarget(
        _ segment: RingsChartLayout.Segment, in layout: RingsChartLayout.Layout
    ) -> ChartHighlight<String>.Target {
        .init(id: segment.path, path: RingsDrawing.path(for: segment, center: layout.center))
    }

    private func hoveredSegment(in layout: RingsChartLayout.Layout) -> RingsChartLayout.Segment? {
        guard let hoveredPath else { return nil }
        return layout.segments.first { $0.path == hoveredPath && $0.depth > 0 }
    }

    private func linkedSegment(in layout: RingsChartLayout.Layout) -> RingsChartLayout.Segment? {
        guard hoveredPath == nil, let listPath = hover?.listPath else { return nil }
        return layout.segments.first { $0.path == listPath && $0.depth == 1 }
    }

    private func centerContent(for layout: RingsChartLayout.Layout) -> RingsCenterLabel.Content {
        guard let segment = hoveredSegment(in: layout) ?? linkedSegment(in: layout) else {
            return .init(name: title, size: root.size, freeBytes: layout.freeBytes)
        }
        return .init(name: segment.name, size: segment.size, fraction: segment.fractionOfRoot)
    }

    private var chartAccessibilityLabel: String {
        let items = String(localized: "\(root.children.count) items")
        return String(localized: "Disk usage chart for \(title), \(items), total size \(ByteFormatter.formatFileSize(root.size))")
    }

    private var accessibilitySegmentList: some View {
        let segments = (layout?.segments ?? []).filter { $0.depth == 1 }
        return VStack {
            ForEach(segments, id: \.path) { segment in
                let percent = String(format: "%.1f", segment.fractionOfRoot * 100)
                Color.clear
                    .accessibilityElement()
                    .accessibilityLabel(segment.name)
                    .accessibilityValue(
                        String(localized: "\(ByteFormatter.formatFileSize(segment.size)), \(percent) percent")
                    )
                    .accessibilityAddTraits(segment.kind == .directory ? .isButton : [])
                    .accessibilityAction {
                        guard segment.kind == .directory else { return }
                        onSelectDirectory(segment.destination ?? segment.path)
                    }
            }
        }
    }

    private var draggableSegment: RingsChartLayout.Segment? {
        guard let hoveredPath,
              let segment = layout?.segments.first(where: { $0.path == hoveredPath })
        else { return nil }
        return isDraggable(segment) ? segment : nil
    }

    private func draggableSegment(at location: CGPoint) -> RingsChartLayout.Segment? {
        guard let segment = layout?.segment(at: location), isDraggable(segment) else { return nil }
        return segment
    }

    private func isDraggable(_ segment: RingsChartLayout.Segment) -> Bool {
        segment.depth >= 1 && segment.location.filePath != nil && segment.kind != .synthetic
    }

    private func collectedFile(for segment: RingsChartLayout.Segment) -> CollectedFile {
        CollectedFile(
            path: segment.path, name: segment.name,
            size: segment.size, isDirectory: segment.kind == .directory
        )
    }

    private func protectedReason(for files: [CollectedFile]) -> String? {
        for file in files {
            if let message = ProtectedPaths.message(for: file.path, name: file.name) {
                return message
            }
        }
        return nil
    }
}
