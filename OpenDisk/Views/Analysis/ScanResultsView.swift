import SwiftUI

struct ScanResultsView<Header: View>: View {
    let items: [FolderItem]
    let displayVersion: Int
    let maxSize: Int64
    let indices: [String: Int]
    var selectedPaths: Set<String> = []
    var focusedPath: String? = nil
    var columns: [FileListColumn] = []
    var kindWidth: CGFloat? = nil
    var selectionFiles: [CollectedFile] = []
    var onQuickLook: ((FolderItem) -> Void)? = nil
    let onSelect: (FolderItem) -> Void
    let onOpen: (FolderItem) -> Void
    @ViewBuilder let header: Header

    var body: some View {
        ScrollViewReader { proxy in
            scrollContent
                .onAppear {
                    guard let focusedPath, indices[focusedPath] != nil else { return }
                    proxy.scrollTo(focusedPath)
                }
                .onChange(of: displayVersion) { previous, _ in
                    guard previous == -1, let focusedPath, indices[focusedPath] != nil else { return }
                    proxy.scrollTo(focusedPath)
                }
                .onChange(of: focusedPath) { _, path in
                    guard let path, indices[path] != nil else { return }
                    proxy.scrollTo(path)
                }
        }
        .task(id: displayVersion) {
            await FileIcon.prewarm(items.prefix(800).compactMap(\.location.filePath))
        }
    }

    @ViewBuilder
    private var scrollContent: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    rows
                }
                .padding(.bottom, 4)
            }
            .safeAreaBar(edge: .top) {
                header
            }
            .scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            pinnedHeaderScrollContent
        }
        #else
        pinnedHeaderScrollContent
        #endif
    }

    private var pinnedHeaderScrollContent: some View {
        ScrollView {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    rows
                } header: {
                    header
                        .background(.background)
                        .overlay(alignment: .bottom) { Divider() }
                }
            }
            .padding(.bottom, 4)
        }
    }

    private var rows: some View {
        ForEach(items, id: \.id) { item in
            FolderRowView(
                item: item,
                index: indices[item.path] ?? 0,
                locationDetail: item.detail,
                isSelected: selectedPaths.contains(item.path)
                    || (item.location.filePath == nil && focusedPath == item.path),
                columns: columns,
                kindWidth: kindWidth,
                selectionFiles: selectionFiles,
                sizeFraction: maxSize > 0 ? Double(item.size) / Double(maxSize) : nil,
                onQuickLook: onQuickLook,
                onSelect: { onSelect(item) },
                onOpen: { onOpen(item) }
            )
            .id(item.path)
        }
    }
}
