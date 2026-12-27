import AppKit
import SwiftUI

private struct RelatedFilesButton: View {
    let suggestion: Collector.RelatedSuggestion
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text(summary)
                    .monospacedDigit()
                    .lineLimit(1)
            } icon: {
                Image(systemName: "plus.circle")
            }
            .foregroundStyle(.tint)
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .help(helpText)
        .accessibilityLabel(Text("Add related app files: \(summary)"))
    }

    private var summary: String {
        String(localized: "\(suggestion.files.count) items") + " · " + ByteFormatter.formatFileSize(suggestion.totalBytes)
    }

    private var helpText: String {
        let kinds = Set(suggestion.files.compactMap(\.relatedKind))
        let labels = ListFormatter.localizedString(byJoining: kinds.map(\.label).sorted())
        var lines = [String(localized: "Adds app files from your Library: \(labels)")]
        if suggestion.coveredCount > 0 {
            lines.append(String(localized: "Items already inside a collected folder aren’t listed again."))
        }
        if !suggestion.restricted.isEmpty {
            let paths = ListFormatter.localizedString(byJoining: suggestion.restricted)
            lines.append(String(localized: "Needs administrator rights and was left out: \(paths)"))
        }
        return lines.joined(separator: "\n")
    }
}

struct CollectedRow: View {
    let file: CollectedFile
    @Environment(CollectorDrag.self) private var drag
    let collector: Collector
    let suggestion: Collector.RelatedSuggestion?
    let onRemove: () -> Void
    let onPreview: () -> Void

    @State private var resolvedIcon: NSImage?

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("collector.remove.\(file.name)")
            .help("Remove from Collector")
            .accessibilityLabel(Text("Remove “\(file.name)” from Collector"))

            Image(nsImage: resolvedIcon
                ?? FileIcon.cached(for: file.path)
                ?? FileIcon.typeIcon(
                    forPathExtension: (file.name as NSString).pathExtension,
                    isDirectory: file.isDirectory
                ))
                .resizable()
                .interpolation(.high)
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)

            if let kind = file.relatedKind {
                HStack(spacing: 6) {
                    Text(isGrouped ? kind.label : "\(appName) \(kind.label)")
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(RelatedFiles.location(of: file.path))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.tertiary)
                }
                .help(relatedHelp(kind))
            } else {
                Text(file.name).lineLimit(1).truncationMode(.middle).help(file.path)
            }

            Spacer(minLength: 8)

            if let suggestion {
                RelatedFilesButton(suggestion: suggestion) {
                    collector.addRelatedFiles(for: file.path)
                }
                .transition(.opacity)
            }

            Text(file.formattedSize)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize()
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .padding(.leading, isGrouped ? 20 : 0)
        .contentShape(Rectangle())
        .fileDrag({ _ in [file] }, exportsFileURLs: false) { files in
            drag.beginDragOut(files, from: collector)
        } onEnd: { operation in
            drag.endDragOut(operation: operation)
        }
        .hoverHighlight(cornerRadius: 10)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Preview"), onPreview)
        .accessibilityAction(named: Text("Show in Finder")) {
            NSWorkspace.shared.activateFileViewerSelecting([file.url])
        }
        .task(id: file.path) {
            guard FileIcon.cached(for: file.path) == nil else { return }
            await FileIcon.warm(file.path)
            guard !Task.isCancelled else { return }
            resolvedIcon = FileIcon.cached(for: file.path)
        }
        .contextMenu {
            Button(action: onPreview) {
                Label("Preview", systemImage: "eye")
            }
            .keyboardShortcut(.space, modifiers: [])

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([file.url])
            } label: {
                Label("Show in Finder", systemImage: "folder")
            }

            Button {
                openInTerminal()
            } label: {
                Label("Open in Terminal", systemImage: "terminal")
            }

            Divider()

            Button(role: .destructive, action: onRemove) {
                Label("Remove “\(file.name)” from Collector", systemImage: "xmark.circle")
            }
            .keyboardShortcut(.delete, modifiers: .command)
        }
    }

    private var isGrouped: Bool {
        file.relatedApp.map(collector.contains(path:)) ?? false
    }

    private var appName: String {
        (((file.relatedApp ?? "") as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    private func relatedHelp(_ kind: RelatedFiles.Kind) -> String {
        kind.mayHoldUserData
            ? String(localized: "\(file.path)\nMay contain documents you created in \(appName).")
            : file.path
    }

    private func openInTerminal() {
        let directory = file.isDirectory
            ? file.path
            : (file.path as NSString).deletingLastPathComponent
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open(
            [URL(fileURLWithPath: directory)],
            withApplicationAt: terminal,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }
}
