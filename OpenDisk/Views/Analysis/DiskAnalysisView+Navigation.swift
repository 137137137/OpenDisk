import SwiftUI

extension DiskAnalysisView {
    var isSearchActive: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var parentPath: String? {
        NavigationHistory.parent(of: currentPath, root: rootPath)
    }

    func reveal(_ path: String) {
        pendingReveal = nil
        guard path != currentPath else { return }
        if path == rootPath {
            guard showContents(of: rootPath) else { return }
            history.reset()
            return
        }
        if analyzer.navigateToPath(path) {
            history.didNavigate(to: path)
        } else if analyzer.isScanning {
            pendingReveal = path
            analyzer.prioritize(path)
        } else {
            navigateToPath(path)
        }
    }

    func navigateToFolder(_ item: FolderItem) {
        guard item.isDirectory else { return }
        navigateToPath(item.path)
    }

    func navigateLeavingSearch(to path: String) {
        exitSearch()
        navigateToPath(path)
    }

    func navigateToPath(_ path: String) {
        if StorageLocation(id: path) == .duplicateFiles {
            if !showsDuplicates { toggleDuplicates() }
            return
        }
        guard path != currentPath else { return }
        let origin = currentPath
        guard showContents(of: path) else { return }
        history.didNavigate(to: path)
        pendingFocus = NavigationHistory.childLeading(to: origin, from: path)
    }

    func showContents(of path: String) -> Bool {
        if analyzer.navigateToPath(path) { return true }
        guard !analyzer.isScanning, StorageLocation(id: path).filePath != nil else { return false }
        scan(path)
        return true
    }

    func goBack() {
        if showsDuplicates {
            exitDuplicates()
            return
        }
        guard let parentPath else { return }
        let origin = analyzer.currentLocation
        guard showContents(of: parentPath) else { return }
        history.didGoBack(from: origin.id)
        pendingFocus = NavigationHistory.childLeading(to: origin.id, from: parentPath)
            ?? (origin.filePath == nil ? origin.id : nil)
    }

    func goForward() {
        guard let target = history.forwardTarget, target != currentPath else { return }
        guard showContents(of: target) else { return }
        _ = history.goForward()
    }

    func openSearchResult(_ item: FolderItem) {
        let destination = item.isDirectory
            ? item.path
            : (item.path as NSString).deletingLastPathComponent
        searchPresented = false
        searchText = ""
        navigateToPath(destination)
    }

    func exitSearch() {
        guard isSearchActive || searchPresented else { return }
        searchPresented = false
        searchText = ""
    }

    func toggleDuplicates() {
        if showsDuplicates {
            exitDuplicates()
            return
        }
        guard analyzer.canFindDuplicates else { return }
        exitSearch()
        selection.reset()
        analyzer.findDuplicates(in: currentPath)
    }

    func exitDuplicates() {
        guard showsDuplicates else { return }
        selection.reset()
        analyzer.duplicates.clear()
    }
}
