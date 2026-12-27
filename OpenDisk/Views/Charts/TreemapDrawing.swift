import AppKit
import CoreText

enum TreemapDrawing {
    private static let colors: [UInt32] = [
        0x4385EB, 0x20B79D, 0xA47AE8, 0xFDA551, 0xEE698E, 0x8AC54C, 0x38B5D8, 0xF0C341
    ]

    static func path(for tile: TreemapLayout.Tile) -> CGPath {
        let gap = tile.depth == 1 ? 1.5 : 0.85
        let rect = tile.frame.insetBy(dx: gap, dy: gap)
        let radius = min(tile.depth == 1 ? 9 : 5, min(rect.width, rect.height) * 0.22)
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    struct Style: Equatable {
        var colorsByKind = false
        var collected: Set<String> = []
    }

    static func draw(
        _ layout: TreemapLayout, in context: CGContext, dark: Bool, highContrast: Bool, style: Style = Style()
    ) {
        for tile in layout.tiles where tile.isVisible {
            let path = path(for: tile)
            let fill = color(for: tile, dark: dark, byKind: style.colorsByKind)
            context.addPath(path)
            context.setFillColor(fill)
            context.fillPath()
            context.addPath(path)
            context.setStrokeColor(CGColor(gray: dark ? 1 : 0, alpha: highContrast ? 0.65 : 0.14))
            context.setLineWidth(highContrast ? 1.4 : 0.7)
            context.strokePath()
            if !style.collected.isEmpty, case .entry(let file) = tile.id, isCollected(file, in: style.collected) {
                drawCollectedMark(over: tile, path: path, in: context, dark: dark)
            }
            if tile.frame.width >= 45 && tile.frame.height >= 21 {
                drawLabel(tile, in: context, dark: dark)
            }
        }
    }

    static func isCollected(_ path: String, in collected: Set<String>) -> Bool {
        if collected.contains(path) { return true }
        var end = path.endIndex
        while let slash = path[..<end].lastIndex(of: "/"), slash > path.startIndex {
            end = slash
            if collected.contains(String(path[..<end])) { return true }
        }
        return false
    }

    private static func drawCollectedMark(
        over tile: TreemapLayout.Tile, path: CGPath, in context: CGContext, dark: Bool
    ) {
        let frame = tile.frame
        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(path)
        context.clip()
        context.setFillColor(CGColor(gray: dark ? 0.11 : 0.96, alpha: 0.6))
        context.fill(frame)
        context.setStrokeColor(CGColor(gray: dark ? 1 : 0, alpha: dark ? 0.22 : 0.18))
        context.setLineWidth(1)
        var x = frame.minX - frame.height
        while x < frame.maxX {
            context.move(to: CGPoint(x: x, y: frame.maxY))
            context.addLine(to: CGPoint(x: x + frame.height, y: frame.minY))
            x += 7
        }
        context.strokePath()
    }

    static func legendColor(for category: FileCategory, dark: Bool) -> CGColor {
        shade(category.color, mix: 0.32, dark: dark)
    }

    private static func shade(_ rgb: UInt32, mix: CGFloat, dark: Bool) -> CGColor {
        func channel(_ shift: Int) -> Double {
            let value = CGFloat((rgb >> shift) & 0xFF) / 255
            return dark ? value * (1 - mix) * 0.78 + 0.025 : value * (1 - mix) + mix
        }
        let fill = ChartPalette.RGB(red: channel(16), green: channel(8), blue: channel(0))
        let scale = dark ? min(1, sqrt(0.15 / fill.relativeLuminance)) : 1
        return CGColor(red: fill.red * scale, green: fill.green * scale, blue: fill.blue * scale, alpha: 1)
    }

    private static func color(for tile: TreemapLayout.Tile, dark: Bool, byKind: Bool) -> CGColor {
        switch tile.id {
        case .freeSpace:
            return CGColor(gray: dark ? 0.19 : 0.91, alpha: 1)
        case .remainder:
            return CGColor(gray: dark ? 0.30 : 0.82, alpha: 1)
        case .entry:
            let tone = CGFloat((tile.variant * 3 + tile.depth) % 5) * 0.052
            if byKind {
                if tile.expanded {
                    let step = CGFloat(min(tile.depth, 5) - 1) * 0.022
                    return CGColor(gray: dark ? 0.17 + step : 0.88 - step, alpha: 1)
                }
                return shade(tile.category.color, mix: 0.3 + tone * 0.6, dark: dark)
            }
            let mix = tile.expanded ? 0.16 + CGFloat(tile.depth - 1) * 0.09 : 0.32 + tone
            return shade(colors[tile.branch % colors.count], mix: mix, dark: dark)
        }
    }

    private static func drawLabel(_ tile: TreemapLayout.Tile, in context: CGContext, dark: Bool) {
        let rect = tile.frame.insetBy(dx: tile.depth == 1 ? 9 : 6, dy: 0)
        let isFree = tile.id == .freeSpace
        let large = !tile.expanded && rect.width >= 100 && rect.height >= 60
        let titleSize: CGFloat = large ? 13 : 11
        let foreground = CGColor(gray: dark ? 1 : 0.05, alpha: 1)
        let text = tile.name.split(whereSeparator: \.isNewline).joined(separator: " ")
        let title = line(text, size: titleSize, weight: .semibold, color: foreground)
        let detail = line(ByteFormatter.formatFileSize(tile.bytes), size: large ? 12 : 10.5, weight: .medium, color: foreground)
        let detailWidth = CGFloat(CTLineGetTypographicBounds(detail, nil, nil, nil))
        let stacked = !tile.expanded && rect.height >= 40 && detailWidth <= rect.width
        let inline = !stacked && rect.width - detailWidth >= 56
        let lockHeight = titleSize - 1
        let lockWidth = tile.isProtected && !isFree && rect.width >= 60 ? (lockHeight * 0.82).rounded() : 0
        let lockSpace = lockWidth > 0 ? lockWidth + 4 : 0
        let titleWidth = (inline ? rect.width - detailWidth - 8 : rect.width) - lockSpace
        let fitted: CTLine
        if CTLineGetTypographicBounds(title, nil, nil, nil) > titleWidth {
            let ellipsis = line("…", size: titleSize, weight: .semibold, color: foreground)
            guard let truncated = CTLineCreateTruncatedLine(title, titleWidth, .end, ellipsis) else { return }
            fitted = truncated
        } else {
            fitted = title
        }

        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        let y = isFree && stacked ? rect.midY - 3 : rect.minY + (large ? 22 : 15)
        if lockWidth > 0 {
            drawLock(
                in: CGRect(x: rect.minX, y: y - lockHeight + 0.5, width: lockWidth, height: lockHeight),
                context: context, dark: dark
            )
        }
        context.textMatrix = .identity
        context.scaleBy(x: 1, y: -1)
        let x = isFree && stacked
            ? rect.midX - CGFloat(CTLineGetTypographicBounds(fitted, nil, nil, nil)) / 2
            : rect.minX + lockSpace
        context.textPosition = CGPoint(x: x, y: -y)
        CTLineDraw(fitted, context)
        if stacked || inline {
            let sizeX = inline ? rect.maxX - detailWidth : (isFree ? rect.midX - detailWidth / 2 : rect.minX)
            context.textPosition = CGPoint(x: sizeX, y: -(stacked ? y + (large ? 17 : 14) : y))
            CTLineDraw(detail, context)
        }
    }

    private static func drawLock(in rect: CGRect, context: CGContext, dark: Bool) {
        let color = NSColor(white: dark ? 1 : 0.05, alpha: 0.85)
        let configuration = NSImage.SymbolConfiguration(pointSize: rect.height, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return }
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        defer { NSGraphicsContext.current = previous }
        let scale = min(rect.width / image.size.width, rect.height / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        image.draw(
            in: CGRect(x: rect.minX, y: rect.midY - size.height / 2, width: size.width, height: size.height),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil
        )
    }

    private static func line(_ text: String, size: CGFloat, weight: NSFont.Weight, color: CGColor) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]))
    }
}
