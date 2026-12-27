#if DEBUG
import SwiftUI

private struct AnalysisPreview: View {
    @State private var count = 3
    @State private var collector = Collector()
    @State private var drag = CollectorDrag()
    @State private var metadata = FileMetadataStore()

    private var items: [FolderItem] {
        let names = [
            "Q3 Board Deck — FINAL (revised) v12 [approved by legal].pdf",
            "نور الهدى عبد الرحمن.heic",
            "Đặng Thị Ngọc Hân.pages",
            "👩🏽‍💻.zip",
            "J"
        ]
        return (0..<count).map { i in
            let name = i < names.count ? names[i] : "IMG_20250914_\(i)_HDR_portrait_edited.HEIC"
            return FolderItem(
                name: name, path: "/Preview/" + name, size: Int64(count - i) * 1_234_567_890,
                isDirectory: false, itemCount: 0
            )
        }
    }

    var body: some View {
        let files = items
        VStack {
            Picker("Rows", selection: $count) {
                Text(verbatim: "Demo").tag(3)
                Text(verbatim: "Worst case").tag(6)
                Text(verbatim: "Empty").tag(0)
                Text(verbatim: "One").tag(1)
                Text(verbatim: "1,000").tag(1000)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if files.isEmpty {
                ContentUnavailableView("Nothing to Show", systemImage: "folder")
            } else {
                ScanResultsView(
                    items: files, displayVersion: count, maxSize: files.first?.size ?? 0,
                    indices: Dictionary(uniqueKeysWithValues: files.enumerated().map { ($1.path, $0) }),
                    onSelect: { _ in }, onOpen: { _ in }
                ) { EmptyView() }
                .environment(\.listScale, ListScale(level: count == 6 ? 7 : ListScale.defaultLevel))
                .environment(\.showsSizeBar, count != 6)
                CollectorOutcome(result: Collector.Result(
                    disposal: .trash, processedBytes: files.first?.size ?? 0, processedCount: 1,
                    failures: count == 6 ? [Collector.Failure(path: files[1].path, error: "Unavailable")] : []
                ))
            }
        }
        .environment(collector)
        .environment(drag)
        .environment(metadata)
        .padding()
        .frame(width: 380, height: 480)
    }
}

#Preview("Analysis lists") { AnalysisPreview() }
#endif
