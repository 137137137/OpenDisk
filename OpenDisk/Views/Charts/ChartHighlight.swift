import SwiftUI

struct ChartHighlight<ID: Hashable>: View {
    struct Target {
        let id: ID
        let path: Path
    }

    let hovered: Target?
    let linked: Target?

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var outline: Color { .primary.opacity(contrast == .increased ? 1 : 0.75) }

    var body: some View {
        ZStack {
            if let hovered {
                hovered.path
                    .fill(.white.opacity(scheme == .dark ? 0.04 : 0.12))
                    .stroke(outline, lineWidth: 2)
                    .id(hovered.id)
                    .transition(.opacity)
            }
            if let linked {
                linked.path.stroke(outline, lineWidth: 2)
            }
        }
        .animation(reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.1), value: hovered?.id)
        .allowsHitTesting(false)
    }
}
