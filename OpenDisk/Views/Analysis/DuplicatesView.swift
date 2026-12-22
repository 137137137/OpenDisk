import SwiftUI

struct DuplicatesView: View {
    let groups: [DuplicateGroup]
    let resultsVersion: Int
    let scopePath: String
    let scopeName: String
    let isRunning: Bool
    let progress: DuplicateSearchProgress
    var selectedPaths: Set<String> = []
    var focusedPath: String? = nil
    var columns: [FileListColumn] = []
    var kindWidth: CGFloat? = nil
    var selectionFiles: [CollectedFile] = []
    var onQuickLook: ((FolderItem) -> Void)? = nil
    let onSelect: (FolderItem) -> Void
    let onOpen: (FolderItem) -> Void
    let onKeepOnly: (FolderItem, DuplicateGroup) -> Void
    let onCancel: () -> Void

    @Environment(\.listScale) private var scale

    var body: some View {
        VStack(spacing: 0) {
            if !isSkipped {
                header
                Divider()
            }
            if isSkipped {
                ContentUnavailableView {
                    Label("Not Checked for Duplicates", systemImage: "square.on.square")
                } description: {
                    Text(rulesText)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isRunning {
                Spacer()
                progressView
                Spacer()
            } else if groups.isEmpty {
                ContentUnavailableView {
                    Label("No Duplicates Found", systemImage: "square.on.square")
                } description: {
                    Text("No identical files of \(minimumSizeText) or more in \(scopeName).")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(groups) { group in
                                groupHeader(group)
                                ForEach(Array(group.files.enumerated()), id: \.element.id) { index, file in
                                    let item = Self.item(for: file)
                                    FolderRowView(
                                        item: item,
                                        index: index,
                                        locationDetail: location(of: item),
                                        isSelected: selectedPaths.contains(item.path),
                                        columns: columns,
                                        kindWidth: kindWidth,
                                        selectionFiles: selectionFiles,
                                        onQuickLook: onQuickLook,
                                        keepOnlyAction: { onKeepOnly(item, group) },
                                        onSelect: { onSelect(item) },
                                        onOpen: { onOpen(item) }
                                    )
                                    .id(item.path)
                                }
                            }
                        }
                        .padding(.bottom, 4)
                    }
                    .onChange(of: focusedPath) { _, path in
                        guard let path else { return }
                        proxy.scrollTo(path)
                    }
                }
                .task(id: resultsVersion) {
                    await FileIcon.prewarm(groups.flatMap { $0.files.map(\.path) })
                }
            }
        }
    }

    static func item(for file: DuplicateFile) -> FolderItem {
        FolderItem(
            name: file.name, path: file.path, size: file.allocatedSize,
            isDirectory: false, itemCount: 0
        )
    }

    private var minimumSizeText: String {
        ByteFormatter.formatFileSize(DuplicateFinder.defaultMinimumSize)
    }

    private var isSkipped: Bool { DuplicateFinder.skipsContents(of: scopePath) }

    private var rulesText: LocalizedStringKey {
        "Only files of \(minimumSizeText) or more are compared. Hidden files, the insides of apps and libraries, and system folders are skipped."
    }

    private var header: some View {
        HStack(spacing: 6) {
            summary
                .foregroundStyle(.secondary)
            Text("· files of \(minimumSizeText) or more")
                .informativeTertiary()
                .lineLimit(1)
                .help(rulesText)
            Spacer()
            if isRunning {
                Button("Cancel", action: onCancel)
                    .controlSize(.small)
            }
        }
        .font(.system(size: scale.headerFontSize - 1))
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    private var summary: Text {
        if isRunning {
            return Text("Looking for duplicates in \(scopeName)…")
        }
        let reclaimable = ByteFormatter.formatFileSize(groups.reduce(0) { $0 + $1.reclaimableBytes })
        return Text("\(groups.count) sets of duplicates") + Text(verbatim: " · ") + Text("\(reclaimable) can be freed")
    }

    private var progressView: some View {
        VStack(spacing: 8) {
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
                    .frame(maxWidth: 260)
            } else {
                ProgressView()
            }
            Text(progressDetail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var progressDetail: String {
        guard progress.filesToCompare > 0 else { return String(localized: "Comparing file sizes…") }
        return String(localized: "Comparing \(progress.filesToCompare) files with matching sizes")
    }

    private func groupHeader(_ group: DuplicateGroup) -> some View {
        HStack(spacing: 6) {
            (Text("\(group.files.count) copies") + Text(verbatim: " · ")
                + Text("\(ByteFormatter.formatFileSize(group.logicalSize)) each"))
                .fontWeight(.medium)
            if group.sharesStorage {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                    .help("Some of these copies are APFS clones that share storage, so deleting them frees less than their size.")
                    .accessibilityLabel(Text("Some copies share storage"))
            }
            Spacer()
            Text("\(ByteFormatter.formatFileSize(group.reclaimableBytes)) can be freed")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .font(.system(size: scale.headerFontSize))
        .lineLimit(1)
        .padding(.horizontal, FileColumns.inset * 2)
        .padding(.top, 10)
        .padding(.bottom, 3)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func location(of item: FolderItem) -> String {
        let parent = (item.path as NSString).deletingLastPathComponent
        if parent == scopePath { return scopeName }
        let prefix = scopePath.directoryPrefix
        if parent.hasPrefix(prefix) { return String(parent.dropFirst(prefix.count)) }
        return (parent as NSString).abbreviatingWithTildeInPath
    }
}
