import SwiftUI

extension CollectorBar {
    var footerBar: some View {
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
                if isEmptyingTrash {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Emptying the Trash…").fontWeight(.medium)
                        Spacer(minLength: 0)
                    }
                    .font(.callout)
                } else if let lastResult, offersTrash {
                    trashedView(lastResult)
                } else if let lastResult {
                    CollectorOutcome(result: lastResult)
                }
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

    private func trashedView(_ result: Collector.Result) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                CollectorOutcome(result: result)
                Button("Dismiss", systemImage: "xmark", action: dismissResult)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Dismiss")
                    .accessibilityIdentifier("collector.dismissResult")
            }
            HStack(spacing: 12) {
                Text("Empty the Trash to free this space.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if canEmptyTrash {
                    Button("Empty Trash…", action: confirmEmptyTrash)
                        .fixedSize()
                        .disabled(isMeasuringTrash)
                        .accessibilityIdentifier("collector.emptyTrash")
                } else {
                    Button("Open Trash", action: TrashBin.openInFinder)
                        .fixedSize()
                        .accessibilityIdentifier("collector.openTrash")
                }
            }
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

    var listPanel: some View {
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

    func noticeBanner(_ text: String) -> some View {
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
}
