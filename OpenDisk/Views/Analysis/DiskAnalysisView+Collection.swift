import StoreKit
import SwiftUI

extension DiskAnalysisView {
    func collectSelection() {
        let listing = listing
        var files = selection.files(in: listing)
        if files.isEmpty, let item = focusedItem, item.location == .purgeableSpace {
            files = [CollectedFile(item)]
        }
        guard !files.isEmpty else { return }
        let next = selection.nextFocus(after: files, in: listing)
        guard collect(files) else { return }
        selection.reset(focusing: next)
    }

    func handleCollectorDrop(_ files: [CollectedFile], at location: CGPoint) -> Bool {
        if drag.draggingOut != nil {
            drag.resolveDragOut(droppedAt: location)
            return true
        }
        return collect(files)
    }

    @discardableResult
    func collect(_ files: [CollectedFile]) -> Bool {
        let expanded = files.flatMap { file in
            file.location == .purgeableSpace
                ? analyzer.cacheEntries
                : [file]
        }
        drag.flagDraggedProtected(nil)
        let allowed = expanded.filter { !ProtectedPaths.isProtected($0.path) }
        guard !allowed.isEmpty, collector.add(allowed) else { return false }
        let collected = collector.pathSet
        selection.remove(allowed.filter { collected.contains($0.path) })
        return true
    }

    func keepOnly(_ item: FolderItem, in group: DuplicateGroup) {
        let added = collector.addDuplicates(in: group, keeping: item.path)
        if !added.isEmpty { selection.remove(added) }
    }

    func askForReviewIfDue(_ isDue: (ReviewPrompt) -> Bool) {
        guard ReviewPrompt.isAvailable, isDue(ReviewPrompt()) else { return }
        Task {
            try? await Task.sleep(for: .seconds(2))
            requestReview()
        }
    }
}
