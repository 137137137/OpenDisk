import SwiftUI

enum ChartStyle: String {
    case rings, treemap

    static let defaultsKey = "chart_style"
}

struct AnalysisInspector: View {
    let rootPath: String
    let rootName: String
    let analyzer: DiskAnalyzer
    let collector: Collector
    let navigate: (String) -> Void
    let goBack: () -> Void
    let handleDrop: ([CollectedFile], CGPoint) -> Bool
    let onDeleted: (Collector.Result) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var height: CGFloat = 480
    @State private var volumeCapacity: VolumeCapacity?
    @AppStorage(FreeSpaceInfo.defaultsKey) private var showFreeSpace = true
    @AppStorage(ChartStyle.defaultsKey) private var chartStyle = ChartStyle.rings
    @State private var isVolumeRoot = false
    @State private var isCollectorTargeted = false

    private func parentName(of path: String) -> String? {
        guard path != rootPath else { return nil }
        let parent = (path as NSString).deletingLastPathComponent
        if parent == rootPath { return rootName }
        let name = (parent as NSString).lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let chartRoot = analyzer.chartRoot {
                    switch chartStyle {
                    case .rings:
                        RingsChartView(
                            root: chartRoot,
                            volumeName: chartRoot.path == rootPath ? rootName : nil,
                            freeBytes: chartFreeBytes,
                            canGoUp: chartRoot.path != rootPath,
                            onSelectDirectory: navigate,
                            onSelectCenter: goBack
                        )
                    case .treemap:
                        TreemapView(
                            root: chartRoot,
                            volumeName: chartRoot.path == rootPath ? rootName : nil,
                            parentName: parentName(of: chartRoot.path),
                            freeBytes: chartFreeBytes,
                            onSelectDirectory: navigate,
                            goBack: goBack
                        )
                        .id(chartRoot.path)
                    }
                } else if analyzer.isScanning || analyzer.isPreparingDirectory || !analyzer.rootItems.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.16), value: chartStyle)
            .padding(8)
            .padding(.bottom, 64)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .overlay(alignment: .bottom) {
            CollectorBar(collector: collector, availableHeight: height, isTargeted: isCollectorTargeted, trashBin: .forScan(of: rootPath), onDeleted: onDeleted)
        }
        .coordinateSpace(.collectorDrop)
        .overlay {
            InAppFileDropTarget(
                onTargetChange: { isCollectorTargeted = $0 },
                perform: handleDrop
            )
        }
        .task(id: showFreeSpace ? analyzer.completionVersion : nil) {
            guard showFreeSpace else { return }
            await refreshIsVolumeRoot()
            guard isVolumeRoot else { return }
            while !Task.isCancelled {
                await refreshVolumeCapacity()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var chartFreeBytes: Int64? {
        guard showFreeSpace, isVolumeRoot, analyzer.currentPath == rootPath,
              let capacity = volumeCapacity, capacity.available > 0
        else { return nil }
        return capacity.available
    }

    private func refreshVolumeCapacity() async {
        let path = rootPath
        guard let capacity = await VolumeProbe.shared.run(
            "capacity:" + path, timeout: VolumeProbe.timeout,
            { DeviceMonitor.volumeCapacity(ofPath: path) }
        ) else { return }
        if !Task.isCancelled, capacity != volumeCapacity { volumeCapacity = capacity }
    }

    private func refreshIsVolumeRoot() async {
        let path = rootPath
        let isVolume = await VolumeProbe.shared.run(
            "is-volume:" + path, timeout: VolumeProbe.timeout
        ) {
            (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isVolumeKey]))?.isVolume ?? false
        }
        if !Task.isCancelled, let isVolume { isVolumeRoot = isVolume }
    }
}
