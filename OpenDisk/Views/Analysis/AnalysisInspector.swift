import SwiftUI

struct AnalysisInspector: View {
    let rootPath: String
    let analyzer: DiskAnalyzer
    let collector: Collector
    let navigate: (String) -> Void
    let goBack: () -> Void
    let handleDrop: ([CollectedFile], CGPoint) -> Bool
    let onDeleted: (Collector.Result) -> Void

    @State private var height: CGFloat = 480
    @State private var volumeCapacity: VolumeCapacity?
    @AppStorage(FreeSpaceInfo.defaultsKey) private var showFreeSpace = true
    @State private var isVolumeRoot = false
    @State private var isCollectorTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let chartRoot = analyzer.chartRoot {
                    RingsChartView(
                        root: chartRoot,
                        freeBytes: chartFreeBytes,
                        onSelectDirectory: navigate,
                        onSelectCenter: goBack
                    )
                } else if analyzer.isScanning || analyzer.isPreparingDirectory || !analyzer.rootItems.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(8)
            .padding(.bottom, 64)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .overlay(alignment: .bottom) {
            CollectorBar(collector: collector, availableHeight: height, isTargeted: isCollectorTargeted, onDeleted: onDeleted)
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
