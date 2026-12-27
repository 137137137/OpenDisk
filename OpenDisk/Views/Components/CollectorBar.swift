import SwiftUI
import AppKit

extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace {
    static var collectorDrop: Self { .named("collectorDrop") }
}

struct CollectorBar: View {
    @Environment(CollectorDrag.self) var drag
    let collector: Collector
    let availableHeight: CGFloat
    var isTargeted: Bool = false
    var onDeleted: (Collector.Result) -> Void

    @State var confirmationRevision = 0
    @State var footerHovered = false
    @State var listHovered = false
    @State private var footerHeight: CGFloat = 0
    @State var showConfirm = false
    @State var previewItem: PreviewItem?
    @State var lastResult: Collector.Result?
    @State var listPinned = false
    @State var previewVisible = false
    @State var runningApps: [String] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    enum Phase: Equatable { case idle, deleting, done }

    var phase: Phase {
        if collector.isDeleting { return .deleting }
        return lastResult == nil ? .idle : .done
    }

    var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
    }

    var footerShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
    }

    var isCompact: Bool {
        phase == .idle && collector.isEmpty && !collecting && !rejecting
    }

    private var listVisible: Bool {
        phase == .idle && !collector.isEmpty && drag.draggingOut == nil
            && (listPinned || previewVisible || isTargeted || voiceOverEnabled)
    }

    var collecting: Bool {
        isTargeted && drag.draggingOut == nil
    }

    var rejecting: Bool {
        phase == .idle && drag.draggedProtectedReason != nil
    }

    private var panelTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom))
    }

    var listHeight: CGFloat {
        let rows = CGFloat(collector.count) * 30 + CGFloat(collector.failureMessages.count) * 76
        return min(600, max(0, availableHeight - footerHeight - 28), rows + 16)
    }

    var body: some View {
        footerBar
            .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .collectorDrop)
            } action: { drag.keepZones["footer"] = $0 }
            .onHover { footerHovered = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
            .overlay(alignment: .bottom) {
                if listVisible {
                    listPanel
                        .onGeometryChange(for: CGRect.self) {
                            $0.frame(in: .collectorDrop)
                        } action: { drag.keepZones["list"] = $0 }
                        .onDisappear { drag.keepZones["list"] = nil }
                        .onHover { listHovered = $0 }
                        .offset(y: -(footerHeight + 8))
                        .transition(panelTransition)
                }
            }
            .overlay(alignment: .bottom) {
                if let notice = collector.blockedNotice {
                    noticeBanner(notice)
                        .offset(y: -(footerHeight + 8))
                        .transition(panelTransition)
                }
            }
            .onChange(of: drag.draggingOut == nil) { _, idle in
                if !idle { listHovered = false; footerHovered = false }
            }
            .onChange(of: collector.isEmpty) {
                if collector.isEmpty { listPinned = false }
            }
            .task(id: footerHovered || listHovered) {
                let hovered = footerHovered || listHovered
                if !hovered { try? await Task.sleep(for: .milliseconds(160)) }
                guard !Task.isCancelled else { return }
                previewVisible = hovered
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.22), value: previewVisible)
            .animation(.unlessReducingMotion(.easeOut(duration: 0.15), reduceMotion), value: collecting)
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.22), value: collector.blockedNotice)
            .animation(.easeOut(duration: 0.15), value: rejecting)
            .onChange(of: collector.blockedNotice) { _, notice in
                if let notice { A11y.announce(notice) }
            }
            .sheet(item: $previewItem) { item in
                QuickLookSheet(url: item.url)
            }
            .onChange(of: collector.revision) {
                if confirmationRevision != collector.revision { showConfirm = false }
            }
            .confirmationDialog(
                "Delete \(collector.count) items?",
                isPresented: $showConfirm,
                titleVisibility: .visible
            ) {
                Button("Delete \(collector.formattedTotal)", role: .destructive) {
                    performDeletion(.delete)
                }
                Button("Move to Trash") {
                    performDeletion(.trash)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(confirmMessage)
            }
    }

    private var confirmMessage: String {
        var parts = [String(localized: "Deleting is permanent and can’t be undone. Moving to the Trash lets you put items back, but the space isn’t freed until you empty the Trash.")]
        if collector.includesAppData {
            parts.append(String(localized: "App data can include documents you created in those apps."))
        }
        if !runningApps.isEmpty {
            let names = ListFormatter.localizedString(byJoining: runningApps)
            parts.append(String(localized: "Quit \(names) before deleting. Open apps can recreate their files."))
        }
        return parts.joined(separator: "\n\n")
    }

    private func performDeletion(_ disposal: Collector.Disposal) {
        let revision = confirmationRevision
        Task {
            guard let result = await collector.deleteAll(disposal, confirmedAt: revision) else { return }
            lastResult = result
            A11y.announce(CollectorOutcome(result: result).announcement)
            if result.processedCount > 0 { onDeleted(result) }
            if !result.failures.isEmpty { listPinned = true }
            try? await Task.sleep(for: .seconds(2))
            lastResult = nil
        }
    }
}
