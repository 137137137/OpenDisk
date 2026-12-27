import SwiftUI
import AppKit
import Quartz

extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace {
    static var collectorDrop: Self { .named("collectorDrop") }
}

struct CollectorBar: View {
    @Environment(CollectorDrag.self) private var drag
    let collector: Collector
    let availableHeight: CGFloat
    var isTargeted: Bool = false
    var onDeleted: (Collector.Result) -> Void

    @State private var confirmationRevision = 0
    @State private var footerHovered = false
    @State private var listHovered = false
    @State private var footerHeight: CGFloat = 0
    @State private var showConfirm = false
    @State private var previewItem: PreviewItem?
    @State private var lastResult: Collector.Result?
    @State private var listPinned = false
    @State private var previewVisible = false
    @State private var runningApps: [String] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    private enum Phase: Equatable { case idle, deleting, done }

    private var phase: Phase {
        if collector.isDeleting { return .deleting }
        return lastResult == nil ? .idle : .done
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
    }

    private var footerShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
    }

    private var isCompact: Bool {
        phase == .idle && collector.isEmpty && !collecting && !rejecting
    }

    private var listVisible: Bool {
        phase == .idle && !collector.isEmpty && drag.draggingOut == nil
            && (listPinned || previewVisible || isTargeted || voiceOverEnabled)
    }

    private var collecting: Bool {
        isTargeted && drag.draggingOut == nil
    }

    private var rejecting: Bool {
        phase == .idle && drag.draggedProtectedReason != nil
    }

    private var panelTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom))
    }

    private var listHeight: CGFloat {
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

    private var footerBar: some View {
        PanelContainer {
            footerContent
                .frame(maxWidth: isCompact ? nil : .infinity)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .panelBackground(
                    tint: rejecting ? .red : (collecting ? .accentColor : nil),
                    in: footerShape
                )
                .overlay {
                    footerShape.strokeBorder(
                        rejecting ? Color.red : (collecting ? Color.accentColor : .clear),
                        lineWidth: 1.5
                    )
                }
        }
    }

    @ViewBuilder
    private var footerContent: some View {
        if rejecting {
            rejectionView
        } else {
            switch phase {
            case .idle:
                if collector.isEmpty { hintView } else { footerRow }
            case .deleting:  deletingView
            case .done:
                if let lastResult { CollectorOutcome(result: lastResult) }
            }
        }
    }

    private var rejectionView: some View {
        HStack(spacing: 8) {
            Image(systemName: "nosign")
                .accessibilityHidden(true)
            Text(drag.draggedProtectedReason ?? "This item can’t be deleted")
                .lineLimit(3)
        }
        .font(.callout)
        .fontWeight(.semibold)
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
    }

    private var footerRow: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(collector.formattedTotal)
                    .font(.headline)
                    .monospacedDigit()
                if collector.failureMessages.isEmpty {
                    Text("\(collector.count) items collected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(collector.failureMessages.count) couldn't be removed")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .contentShape(Rectangle())
            .fileDrag({ _ in collector.items }, exportsFileURLs: false) { files in
                drag.beginDragOut(files, from: collector)
            } onEnd: { operation in
                drag.endDragOut(operation: operation)
            }
            Spacer(minLength: 0)
            Button {
                listPinned.toggle()
                if !listPinned {
                    footerHovered = false
                    listHovered = false
                    previewVisible = false
                }
            } label: {
                Label("Collected items", systemImage: listPinned ? "pin.fill" : "list.bullet")
                    .labelStyle(.iconOnly)
            }
            .accessibilityIdentifier("collector.review")
            .accessibilityLabel(listPinned ? Text("Unpin collected items") : Text("Pin collected items"))
            .help(listPinned ? Text("Unpin collected items (⌥⌘L)") : Text("Pin collected items (⌥⌘L)"))
            .keyboardShortcut("l", modifiers: [.option, .command])
            DeleteButton {
                runningApps = RelatedFiles.runningAppNames(in: collector.items)
                confirmationRevision = collector.revision
                showConfirm = true
            }
            .accessibilityIdentifier("collector.delete")
            .disabled(collector.isEmpty || collector.isDeleting)
        }
    }

    private var hintView: some View {
        HStack(spacing: 8) {
            Image(systemName: collecting ? "arrow.down.circle.fill" : "arrow.down.circle.dotted")
                .accessibilityHidden(true)
            Text(collecting ? "Release to collect" : "Drop files to collect")
        }
        .font(.callout)
        .fontWeight(collecting ? .semibold : .medium)
        .foregroundStyle(.primary)
        .frame(maxWidth: collecting ? .infinity : nil)
        .help("Drag files or folders here to stage them for deletion")
        .padding(.vertical, 2)
    }

    private var deletingView: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    Text(deletingTitle)
                        .help(deletingTitle)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let progress = collector.deletionProgress {
                        let amount = Text(ByteFormatter.formatFileSize(progress.processedBytes))
                            .fontWeight(.semibold)
                            .foregroundStyle(.primary)
                        let processed = progress.disposal == .trash ? Text("Moved \(amount)") : Text("Deleted \(amount)")
                        let count = Text("\(progress.completed) of \(progress.total)")
                        Text("\(processed) · \(count)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    }
                }
                Spacer()
            }
            if let progress = collector.deletionProgress, progress.total > 0 {
                ProgressView(
                    value: Double(min(progress.completed, progress.total)),
                    total: Double(progress.total)
                )
                .progressViewStyle(.linear)
                .controlSize(.small)
            }
        }
    }

    private var deletingTitle: String {
        let toTrash = collector.deletionProgress?.disposal == .trash
        if let name = collector.deletionProgress?.currentName, !name.isEmpty {
            return toTrash ? String(localized: "Moving \(name) to the Trash…") : String(localized: "Deleting \(name)…")
        }
        return toTrash ? String(localized: "Moving to the Trash…") : String(localized: "Deleting…")
    }

    private var listPanel: some View {
        PanelContainer {
            ScrollView {
                let suggestions = collector.relatedSuggestions
                LazyVStack(spacing: 2) {
                    ForEach(collector.items) { file in
                        CollectedRow(
                            file: file,
                            collector: collector,
                            suggestion: suggestions[file.path],
                            onRemove: { collector.remove(file) },
                            onPreview: { previewItem = PreviewItem(url: file.url) }
                        )
                        if let message = collector.failureMessages[file.path] {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: file.path)
                                    .foregroundStyle(.secondary)
                                Text(verbatim: message)
                            }
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 6)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("collector.failure.\(file.name)")
                        }
                    }
                }
                .padding(6)
            }
            .frame(height: listHeight)
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityLabel(Text("Collected items"))
            .panelBackground(in: shape)
        }
    }

    private func noticeBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .fontWeight(.medium)
        .foregroundStyle(.primary)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelBackground(tint: .orange, in: shape)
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

struct CollectorOutcome: View {
    let result: Collector.Result

    private var processed: String? {
        guard result.processedCount > 0 else { return nil }
        let amount = ByteFormatter.formatFileSize(result.processedBytes)
        return result.disposal == .trash
            ? String(localized: "Moved \(amount) to the Trash")
            : String(localized: "Deleted \(amount)")
    }

    private var failure: String? {
        guard !result.failures.isEmpty else { return nil }
        return String(localized: "\(result.failures.count) couldn't be removed")
    }

    var announcement: String {
        [processed, failure].compactMap { $0 }.joined(separator: ". ")
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: result.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(result.failures.isEmpty ? Color.green : Color.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let processed { Text(processed) }
                if let failure { Text(failure).fontWeight(.medium) }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}

private struct PreviewItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct QuickLookSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            QuickLookView(url: url)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(10)
        }
        .frame(width: 680, height: 520)
    }
}

private struct QuickLookView: NSViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        if let preview = QLPreviewView(frame: .zero, style: .normal) {
            preview.autostarts = true
            preview.previewItem = url as NSURL
            preview.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(preview)
            NSLayoutConstraint.activate([
                preview.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                preview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                preview.topAnchor.constraint(equalTo: container.topAnchor),
                preview.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
            context.coordinator.preview = preview
        }
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.preview?.previewItem = url as NSURL
    }

    final class Coordinator {
        var preview: QLPreviewView?
    }
}

private struct DeleteButton: View {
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

private struct PanelContainer<Content: View>: View {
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

private extension View {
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
