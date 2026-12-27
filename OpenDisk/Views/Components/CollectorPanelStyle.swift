import SwiftUI
import AppKit

struct DeleteButton: View {
    let action: () -> Void

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            Button(action: action) {
                Text("Delete").fontWeight(.semibold)
            }
            .buttonStyle(.glassProminent)
            .tint(.red)
        } else {
            legacy
        }
        #else
        legacy
        #endif
    }

    private var legacy: some View {
        Button(action: action) {
            Text("Delete")
                .fontWeight(.semibold)
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color(nsColor: .systemRed), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct PanelContainer<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            GlassEffectContainer(content: content)
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

extension View {
    @ViewBuilder
    func panelBackground(tint: Color? = nil, in shape: RoundedRectangle) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            glassEffect(tint.map { Glass.regular.tint($0) } ?? .regular, in: shape)
        } else {
            materialPanelBackground(tint: tint, in: shape)
        }
        #else
        materialPanelBackground(tint: tint, in: shape)
        #endif
    }

    func materialPanelBackground(tint: Color?, in shape: RoundedRectangle) -> some View {
        background {
            ZStack {
                shape.fill(.regularMaterial)
                if let tint { shape.fill(tint.opacity(0.18)) }
            }
            .shadow(color: .black.opacity(0.18), radius: 10, y: 3)
        }
    }
}
