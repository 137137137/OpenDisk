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
    var trashBin = TrashBin(directories: [TrashBin.homeDirectory])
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
    @State var trashContents: TrashBin.Contents?
    @State private var resultVersion = 0
    @State private var resultRevision = 0
    @State var canEmptyTrash = false
    @State var isMeasuringTrash = false
    @State var isEmptyingTrash = false
    @State var showEmptyTrash = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    enum Phase: Equatable { case idle, deleting, done }

    var phase: Phase {
        if collector.isDeleting { return .deleting }
        return lastResult == nil && !isEmptyingTrash ? .idle : .done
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
                if offeredTrash, !isEmptyingTrash, collector.revision != resultRevision { dismissResult() }
            }
            .confirmationDialog(
                "Empty the Trash?", isPresented: $showEmptyTrash, titleVisibility: .visible, presenting: trashContents
            ) { contents in
                Button("Empty Trash", role: .destructive) { emptyTrash(contents) }
                Button("Cancel", role: .cancel) {}
            } message: { contents in
                Text("Everything in the Trash (\(ByteFormatter.formatFileSize(contents.bytes))) will be permanently deleted, including items you put there outside OpenDisk. You can’t undo this.")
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
            canEmptyTrash = disposal == .trash ? await trashBin.hasReadableItems() : false
            show(result)
            A11y.announce(CollectorOutcome(result: result).announcement)
            if result.processedCount > 0 { onDeleted(result) }
            if !result.failures.isEmpty { listPinned = true }
            if offersTrash { return }
            await dismissResult(after: .seconds(2))
        }
    }

    private var offeredTrash: Bool {
        guard let lastResult else { return false }
        return lastResult.disposal == .trash && lastResult.processedCount > 0
    }

    var offersTrash: Bool { offeredTrash && collector.isEmpty }

    func confirmEmptyTrash() {
        guard !isMeasuringTrash else { return }
        isMeasuringTrash = true
        Task {
            let contents = await trashBin.contents()
            isMeasuringTrash = false
            guard offersTrash else { return }
            guard let contents else { return dismissResult() }
            trashContents = contents
            showEmptyTrash = true
        }
    }

    private func show(_ result: Collector.Result) {
        resultVersion += 1
        resultRevision = collector.revision
        lastResult = result
    }

    private func dismissResult(after delay: Duration) async {
        let version = resultVersion
        try? await Task.sleep(for: delay)
        if version == resultVersion { dismissResult() }
    }

    func dismissResult() {
        lastResult = nil
        trashContents = nil
        showEmptyTrash = false
    }

    private func emptyTrash(_ contents: TrashBin.Contents) {
        guard !isEmptyingTrash else { return }
        isEmptyingTrash = true
        Task {
            let outcome = await trashBin.empty(contents)
            isEmptyingTrash = false
            trashContents = nil
            let result = Collector.Result(
                disposal: .delete, processedBytes: outcome.removedBytes,
                processedCount: outcome.removedCount, failures: outcome.failures
            )
            show(result)
            A11y.announce(CollectorOutcome(result: result).announcement)
            if result.processedCount > 0 { onDeleted(result) }
            await dismissResult(after: .seconds(result.failures.isEmpty ? 2 : 6))
        }
    }
}
