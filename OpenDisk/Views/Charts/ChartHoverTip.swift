import SwiftUI

enum ChartTipRenderer {
    private static let padding = CGSize(width: 8, height: 5)
    private static let pointerOffset = CGPoint(x: 14, y: -28)

    static func draw(
        name: String,
        size: Int64,
        fractionOfRoot: Double,
        near location: CGPoint,
        highContrast: Bool = false,
        in context: inout GraphicsContext,
        bounds: CGSize
    ) {
        guard bounds.width > padding.width * 2 + 8 else { return }
        let title = context.resolve(
            Text(verbatim: name.split(whereSeparator: \.isNewline).joined(separator: " ")).font(.caption).fontWeight(.semibold)
                .foregroundStyle(.white)
        )
        let percent = String(format: "%.1f", fractionOfRoot * 100)
        let detail = context.resolve(
            Text("\(ByteFormatter.formatFileSize(size)) · \(percent)%")
                .font(.caption2)
                .foregroundStyle(.white.opacity(highContrast ? 1 : 0.85))
        )

        let maxTextWidth = min(280, bounds.width - padding.width * 2 - 8)
        let titleSize = title.measure(in: CGSize(width: maxTextWidth, height: 40))
        let detailSize = detail.measure(in: CGSize(width: maxTextWidth, height: 40))
        let pill = CGSize(
            width: max(titleSize.width, detailSize.width) + padding.width * 2,
            height: titleSize.height + detailSize.height + 2 + padding.height * 2
        )

        var origin = CGPoint(
            x: location.x + pointerOffset.x,
            y: location.y + pointerOffset.y - pill.height / 2
        )
        if origin.x + pill.width > bounds.width - 4 {
            origin.x = location.x - pointerOffset.x - pill.width
        }
        origin.x = min(max(origin.x, 4), max(bounds.width - pill.width - 4, 4))
        origin.y = min(max(origin.y, 4), max(bounds.height - pill.height - 4, 4))

        let rect = CGRect(origin: origin, size: pill)
        context.fill(
            Path(roundedRect: rect, cornerRadius: 6, style: .continuous),
            with: .color(.black.opacity(highContrast ? 0.95 : 0.8))
        )
        context.draw(title, in: CGRect(
            x: rect.minX + padding.width, y: rect.minY + padding.height,
            width: titleSize.width, height: titleSize.height
        ))
        context.draw(detail, at: CGPoint(
            x: rect.minX + padding.width + detailSize.width / 2,
            y: rect.minY + padding.height + titleSize.height + 2 + detailSize.height / 2
        ))
    }
}
