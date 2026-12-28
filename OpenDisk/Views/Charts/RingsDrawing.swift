import SwiftUI

struct RingsStaticLayer: View, Equatable {
    let layout: RingsChartLayout.Layout
    let style: RingsDrawing.Style

    var body: some View {
        Canvas { context, _ in
            RingsDrawing.drawTrack(layout: layout, in: &context)
            for segment in layout.segments where segment.depth > 0 {
                RingsDrawing.draw(segment, layout: layout, style: style, in: &context)
            }
        }
    }
}

struct RingsCenterLabel: View {
    struct Content: Equatable {
        let name: String
        let size: Int64
        var freeBytes: Int64?
        var fraction: Double?
    }

    let content: Content
    let radius: CGFloat
    let canGoUp: Bool
    let highlighted: Bool

    private var detail: Text? {
        if let fraction = content.fraction {
            return Text(fraction, format: .percent.precision(.fractionLength(1)))
        }
        return content.freeBytes.map { Text("\(ByteFormatter.formatFileSize($0)) free") }
    }

    var body: some View {
        VStack(spacing: 1) {
            if radius >= 28 {
                Text(verbatim: content.name.split(whereSeparator: \.isNewline).joined(separator: " "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
            }
            Text(ByteFormatter.formatFileSize(content.size))
                .font(.system(size: min(max(radius * 0.3, 11), 20), weight: .semibold))
                .monospacedDigit()
                .minimumScaleFactor(0.5)
            if let detail, radius >= 40 {
                detail
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .minimumScaleFactor(0.7)
            }
        }
        .lineLimit(1)
        .frame(width: radius * 1.7, height: radius * 1.7)
        .overlay(alignment: .top) {
            if canGoUp, radius >= 32 {
                Image(systemName: "chevron.up")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(highlighted ? .primary : .tertiary)
                    .padding(.top, radius * 0.16)
            }
        }
        .background {
            Circle()
                .fill(.primary.opacity(canGoUp && highlighted ? 0.08 : 0))
                .frame(width: radius * 2 - 8, height: radius * 2 - 8)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

enum RingsDrawing {
    struct Style: Equatable {
        var dark = false
        var highContrast = false
    }

    private static let gap: CGFloat = 1.5
    private static let cornerRadius: CGFloat = 2.5
    private static let deepestLabel = 3
    private static let shapedScripts: ClosedRange<UInt32> = 0x0590...0x109F

    static func drawTrack(layout: RingsChartLayout.Layout, in context: inout GraphicsContext) {
        guard let ring = layout.segments.first(where: { $0.depth == 1 }) else { return }
        let radius = (ring.innerRadius + ring.outerRadius) / 2
        let track = Path(ellipseIn: CGRect(
            x: layout.center.x - radius, y: layout.center.y - radius, width: radius * 2, height: radius * 2
        ))
        context.stroke(
            track, with: .color(.primary.opacity(0.05)),
            lineWidth: ring.outerRadius - ring.innerRadius - gap
        )
    }

    static func draw(
        _ segment: RingsChartLayout.Segment,
        layout: RingsChartLayout.Layout,
        style: Style,
        in context: inout GraphicsContext
    ) {
        let fill = (segment.location == .freeSpace
            ? ChartPalette.freeSpace(dark: style.dark)
            : ChartPalette.ring(branch: segment.branch, hueShift: segment.hueShift, depth: segment.depth, dark: style.dark)).color
        let corner = corner(of: segment)
        let sector = sectorPath(for: segment, center: layout.center, inset: gap / 2 + corner)
        context.fill(sector, with: .color(fill))
        context.stroke(
            sector, with: .color(fill), style: StrokeStyle(lineWidth: corner * 2, lineJoin: .round)
        )
        if style.highContrast {
            context.stroke(
                sectorPath(for: segment, center: layout.center, inset: gap / 2),
                with: .color(.primary.opacity(0.65)), lineWidth: 1
            )
        }
        if segment.depth <= deepestLabel {
            drawLabel(for: segment, layout: layout, color: style.dark ? .white : Color(white: 0.05), in: &context)
        }

        if segment.hasHiddenChildren {
            let radius = segment.outerRadius + RingsChartLayout.continuedEdgeGap
            let trim = Double(gap / radius)
            guard segment.sweep > trim * 2 else { return }
            var edge = Path()
            edge.addArc(
                center: layout.center, radius: radius,
                startAngle: .radians(segment.startAngle + trim),
                endAngle: .radians(segment.startAngle + segment.sweep - trim),
                clockwise: false
            )
            context.stroke(
                edge, with: .color(fill.opacity(style.highContrast ? 1 : 0.5)),
                style: StrokeStyle(lineWidth: RingsChartLayout.continuedEdgeWidth, lineCap: .round)
            )
        }
    }

    static func path(for segment: RingsChartLayout.Segment, center: CGPoint) -> Path {
        let corner = corner(of: segment)
        let sector = sectorPath(for: segment, center: center, inset: gap / 2 + corner)
        guard corner > 0 else { return sector }
        return sector.union(sector.strokedPath(StrokeStyle(lineWidth: corner * 2, lineJoin: .round)))
    }

    private static func corner(of segment: RingsChartLayout.Segment) -> CGFloat {
        let midRadius = (segment.innerRadius + segment.outerRadius) / 2
        let extent = min(CGFloat(segment.sweep) * midRadius, segment.outerRadius - segment.innerRadius) - gap
        return min(cornerRadius, max(extent * 0.3, 0))
    }

    private static func sectorPath(
        for segment: RingsChartLayout.Segment, center: CGPoint, inset: CGFloat
    ) -> Path {
        let inner = segment.innerRadius + inset
        let outer = segment.outerRadius - inset
        let isFullCircle = segment.sweep >= 2 * .pi - 0.001
        var path = Path()
        if isFullCircle {
            let radius = (inner + outer) / 2
            path.addEllipse(in: CGRect(
                x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2
            ))
            return path.strokedPath(StrokeStyle(lineWidth: outer - inner))
        }

        func angles(at radius: CGFloat) -> (Angle, Angle) {
            let trim = min(Double(inset / max(radius, 1)), segment.sweep / 2)
            return (.radians(segment.startAngle + trim), .radians(segment.startAngle + segment.sweep - trim))
        }
        let (outerStart, outerEnd) = angles(at: outer)
        let (innerStart, innerEnd) = angles(at: inner)
        path.addArc(center: center, radius: outer, startAngle: outerStart, endAngle: outerEnd, clockwise: false)
        path.addArc(center: center, radius: inner, startAngle: innerEnd, endAngle: innerStart, clockwise: true)
        path.closeSubpath()
        return path
    }

    private static func drawLabel(
        for segment: RingsChartLayout.Segment,
        layout: RingsChartLayout.Layout,
        color: Color,
        in context: inout GraphicsContext
    ) {
        let midRadius = (segment.innerRadius + segment.outerRadius) / 2
        let thickness = segment.outerRadius - segment.innerRadius
        let arcLength = CGFloat(segment.sweep) * midRadius
        guard thickness >= 14, arcLength >= 30, segment.name.count < 80 else { return }

        let font = Font.system(size: segment.depth == 1 ? 11 : 10, weight: segment.depth == 1 ? .semibold : .medium)
        let unbounded = CGSize(width: CGFloat.greatestFiniteMagnitude, height: 40)
        let bisector = segment.startAngle + segment.sweep / 2
        let readsReversed = sin(bisector) > 0
        let direction: Double = readsReversed ? -1 : 1
        let name = segment.name.split(whereSeparator: \.isNewline).joined(separator: " ")

        if name.unicodeScalars.contains(where: { shapedScripts.contains($0.value) }) {
            let text = context.resolve(Text(verbatim: name).font(font).foregroundColor(color))
            let size = text.measure(in: unbounded)
            let bow = size.width * size.width / (8 * midRadius)
            guard size.width <= arcLength - 14, size.height + bow * 2 <= thickness else { return }
            var textContext = context
            textContext.translateBy(
                x: layout.center.x + cos(bisector) * midRadius,
                y: layout.center.y + sin(bisector) * midRadius
            )
            textContext.rotate(by: .radians(bisector + direction * .pi / 2))
            textContext.draw(text, at: .zero)
            return
        }

        let glyphs = name.map { context.resolve(Text(String($0)).font(font).foregroundColor(color)) }
        let widths = glyphs.map { $0.measure(in: unbounded).width }
        let totalWidth = widths.reduce(0, +)
        guard totalWidth <= arcLength - 14 else { return }

        var cursor = bisector - direction * Double(totalWidth / midRadius) / 2

        for (glyph, width) in zip(glyphs, widths) {
            let glyphAngle = Double(width / midRadius)
            let angle = cursor + direction * glyphAngle / 2
            var glyphContext = context
            glyphContext.translateBy(
                x: layout.center.x + cos(angle) * midRadius,
                y: layout.center.y + sin(angle) * midRadius
            )
            glyphContext.rotate(by: .radians(angle + direction * .pi / 2))
            glyphContext.draw(glyph, at: .zero)
            cursor += direction * glyphAngle
        }
    }
}
