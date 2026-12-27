#if DEBUG
import SwiftUI

struct UITestFixture: View {
    private static let token = ProcessInfo.processInfo.environment["OPENDISK_UI_TEST_ID"]
    static var requested: Bool { token != nil }

    @State private var access = ScanAccess()

    var body: some View {
        if let token = Self.token, let id = UUID(uuidString: token),
           let path = ProcessInfo.processInfo.environment["OPENDISK_UI_TEST_ROOT"] {
            let root = URL(fileURLWithPath: path, isDirectory: true)
            if root.lastPathComponent == "OpenDiskUITests-\(id.uuidString)", root.resolvingSymlinksInPath().path == path {
                let scanner = UITestScanner(
                    root: root.path, pauseFirstScan: ProcessInfo.processInfo.environment["OPENDISK_PAUSE_FIRST_SCAN"] == "1"
                )
                let analyzer = DiskAnalyzer(rootPath: root.path, scanner: scanner, skeleton: { _ in nil })
                let refuse: FileDisposal.Operation = { _ in throw CocoaError(.fileWriteNoPermission) }
                NavigationStack {
                    DiskAnalysisView(
                        rootPath: root.path, rootName: "Fixture", analyzer: analyzer,
                        collector: Collector(trasher: refuse, remover: refuse)
                    )
                }
                .environment(access)
                .frame(minWidth: 980, idealWidth: 1100, minHeight: 600, idealHeight: 700)
            }
        }
    }
}

actor UITestScanner: DiskScanning {
    private let root: String
    private var pause: Bool
    private var pendingCancellation: AsyncStream<Void>?

    init(root: String, pauseFirstScan: Bool) {
        self.root = root
        pause = pauseFirstScan
    }

    func scan(path: String, onEvent: @escaping @Sendable (ScanEvent) -> Void) async -> ScanResult {
        guard path == root else { return ScanResult(rootPath: root, tree: FileTree(rootName: root)) }
        if pause {
            pause = false
            let cancelled = AsyncStream<Void>.makeStream()
            pendingCancellation = cancelled.stream
            var partial = FileTree(rootName: root)
            partial.addNode(name: "Pending", parent: 0, size: 0, isDirectory: true)
            onEvent(.partial(PartialScanResult(sequence: 1, tree: partial)))
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            for await _ in gate.stream {}
            if Task.isCancelled { cancelled.continuation.finish() }
            return ScanResult(rootPath: root, tree: partial)
        }
        if let pendingCancellation {
            for await _ in pendingCancellation {}
            self.pendingCancellation = nil
        }
        let flag = CancellationFlag()
        var tree = await withTaskCancellationHandler {
            await TraversalScanner.scan(
                path: root, rootName: root, metrics: ScanMetrics(), isCancelled: { flag.isCancelled }
            )
        } onCancel: {
            flag.cancel()
        }
        tree.rollUpDirectorySizes()
        return ScanResult(rootPath: root, tree: tree)
    }
}
#endif
