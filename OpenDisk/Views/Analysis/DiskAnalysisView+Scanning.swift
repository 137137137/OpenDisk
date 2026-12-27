import SwiftUI

extension DiskAnalysisView {
    func refresh() {
        metadataStore.removeAll()
        scan(analyzer.currentLocation.filePath ?? rootPath)
    }

    func rescanFromTop() {
        metadataStore.removeAll()
        history.reset()
        scan(rootPath)
    }

    func scan(_ path: String) {
        guard hasInitiallyScanned else { return }
        analyzer.startScan(path) { [scanAccess, rootPath] in
            await scanAccess.beginAccessWithoutBlocking(toPath: rootPath)
        }
    }

    func rescanWhenResponding() async {
        guard analyzer.unavailability == .notResponding else { return }
        let path = rootPath
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            let availability = await VolumeProbe.shared.availability(ofPath: path)
            guard !Task.isCancelled else { return }
            if availability != .notResponding {
                scan(path)
                return
            }
        }
    }

    func recordSidebarFolderSizes() {
        guard !analyzer.rootItems.isEmpty else { return }
        for path in sidebarFolders.paths where SidebarFolders.path(path, isInside: rootPath) {
            if let size = analyzer.size(ofPath: path) {
                FolderSizeStore.shared.record(size, for: path)
            }
        }
    }
}
