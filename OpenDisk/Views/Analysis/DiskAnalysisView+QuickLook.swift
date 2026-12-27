import AppKit
import QuickLook
import QuickLookUI
import SwiftUI

extension DiskAnalysisView {
    func toggleQuickLook() {
        if quickLookURL != nil {
            quickLookURL = nil
            return
        }
        guard let target = quickLookTarget else { return }
        quickLookURL = target
        centerQuickLookPanel()
    }

    func quickLook(_ item: FolderItem) {
        guard item.location.filePath != nil else { return }
        selection.reset(focusing: item.path)
        quickLookURL = URL(fileURLWithPath: item.path)
        centerQuickLookPanel()
    }

    func centerQuickLookPanel(attempts: Int = 10) {
        guard quickLookURL != nil else { return }
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(), panel.isVisible,
              let window = NSApp.mainWindow else {
            if attempts > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                    centerQuickLookPanel(attempts: attempts - 1)
                }
            }
            return
        }
        var frame = panel.frame
        frame.origin = NSPoint(
            x: window.frame.midX - frame.width / 2,
            y: window.frame.midY - frame.height / 2
        )
        if let screen = (window.screen ?? NSScreen.main)?.visibleFrame {
            frame.origin.x = min(
                max(frame.origin.x, screen.minX),
                max(screen.minX, screen.maxX - frame.width)
            )
            frame.origin.y = min(
                max(frame.origin.y, screen.minY),
                max(screen.minY, screen.maxY - frame.height)
            )
        }
        panel.setFrame(frame, display: true)
    }

    var quickLookTarget: URL? {
        if let selected = selection.files(in: listing).first { return selected.url }
        guard let path = focusedItem?.location.filePath else { return nil }
        return URL(fileURLWithPath: path)
    }
}
