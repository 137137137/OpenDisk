import AppKit
import SwiftUI

extension DiskAnalysisView {
    func perform(_ match: KeyBindingStore.Match) {
        switch match.action {
        case .moveDown:
            moveFocus(by: 1, extending: match.extendsSelection)
        case .moveUp:
            moveFocus(by: -1, extending: match.extendsSelection)
        case .openSelected:
            openFocusedItem()
        case .enclosingFolder:
            goBack()
        case .addToCollector:
            collectSelection()
        case .quickLook:
            toggleQuickLook()
        case .showInFinder:
            showSelectionInFinder()
        case .selectAll:
            selectAllItems()
        }
    }

    var focusedItem: FolderItem? { selection.focused(in: listing) }

    func moveFocus(by offset: Int, extending: Bool) {
        let next = selection.move(by: offset, extending: extending, in: listing)
        if quickLookURL != nil, let path = next?.location.filePath {
            quickLookURL = URL(fileURLWithPath: path)
        }
    }

    func openFocusedItem() {
        if let item = focusedItem { openRow(item) }
    }

    func showSelectionInFinder() {
        var paths = selection.files(in: listing).map(\.path)
        if paths.isEmpty, let path = focusedItem?.location.filePath { paths = [path] }
        guard !paths.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
    }

    func selectAllItems() {
        selection.selectAll(in: listing)
    }

    func selectRow(_ item: FolderItem) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        selection.select(item, in: listing, extending: modifiers.contains(.shift), toggling: modifiers.contains(.command))
    }

    func openRow(_ item: FolderItem) {
        if isSearchActive {
            selection.reset()
            openSearchResult(item)
        } else if item.isDirectory {
            selection.reset()
            navigateToFolder(item)
        } else {
            quickLook(item)
        }
    }
}
