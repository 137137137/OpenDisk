import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let collectedFile = UTType(exportedAs: "ideals.OpenDisk.collected-file", conformingTo: .data)
}

extension NSPasteboard.PasteboardType {
    static let collectedFile = NSPasteboard.PasteboardType(UTType.collectedFile.identifier)
}

final class FileDragItem: NSObject, NSPasteboardWriting {
    let file: CollectedFile
    let exportsFileURL: Bool

    init(_ file: CollectedFile, exportsFileURL: Bool = true) {
        self.file = file
        self.exportsFileURL = exportsFileURL
    }

    private var fileURL: NSURL? {
        exportsFileURL && file.location.filePath != nil ? file.url as NSURL : nil
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        fileURL?.writableTypes(for: pasteboard) ?? [.collectedFile]
    }

    func writingOptions(
        forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard
    ) -> NSPasteboard.WritingOptions {
        fileURL?.writingOptions(forType: type, pasteboard: pasteboard) ?? []
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        guard let fileURL else { return try? JSONEncoder().encode(file) }
        return fileURL.pasteboardPropertyList(forType: type)
    }
}

@MainActor
final class FileDragSource: NSObject, NSDraggingSource {
    static let shared = FileDragSource()
    static let filesMovedNotification = Notification.Name("OpenDisk.FileDragSource.filesMoved")

    private static let maxPreviewImages = 12
    private var onEnd: ((NSDragOperation) -> Void)?
    private(set) var activeFiles: [CollectedFile]?

    /// Starts a drag from the current mouse event and retains the selection for in-app drops.
    ///
    /// - Parameters:
    ///   - files: The full selection, including entries beyond the preview image limit.
    ///   - exportsFileURLs: Set to `false` for Collector drags to keep file URLs off
    ///     the pasteboard. Virtual rows never export URLs.
    ///   - onEnd: Receives the final drag operation, or an empty mask on cancellation.
    /// - Returns: Whether a session started. Only a started session calls `onEnd`.
    @discardableResult
    func begin(
        _ files: [CollectedFile],
        exportsFileURLs: Bool = true,
        onEnd: @escaping (NSDragOperation) -> Void
    ) -> Bool {
        guard !files.isEmpty,
              let event = NSApp.currentEvent,
              event.type == .leftMouseDragged || event.type == .leftMouseDown,
              let view = event.window?.contentView
        else { return false }

        let cursor = view.convert(event.locationInWindow, from: nil)
        let items = files.enumerated().map { index, file in
            let item = NSDraggingItem(
                pasteboardWriter: FileDragItem(file, exportsFileURL: exportsFileURLs)
            )
            let image = index < Self.maxPreviewImages ? Self.previewImage(for: file) : nil
            let size = image?.size ?? NSSize(width: 32, height: 32)
            let offset = CGFloat(min(index, Self.maxPreviewImages)) * 3
            let origin = NSPoint(
                x: cursor.x - 14 + offset,
                y: cursor.y - size.height / 2 + (view.isFlipped ? offset : -offset)
            )
            item.setDraggingFrame(NSRect(origin: origin, size: size), contents: image)
            return item
        }

        finish()
        self.onEnd = onEnd
        activeFiles = files
        let session = view.beginDraggingSession(with: items, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = exportsFileURLs
        return true
    }

    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        Self.operationMask(for: context)
    }

    nonisolated static func operationMask(for context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.copy, .generic] : [.copy, .move, .generic]
    }

    func draggingSession(
        _ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation
    ) {
        let files = activeFiles ?? []
        finish(operation)
        if !operation.isDisjoint(with: [.move, .generic]),
           files.contains(where: { $0.location.filePath != nil && !FileManager.default.fileExists(atPath: $0.path) }) {
            NotificationCenter.default.post(name: Self.filesMovedNotification, object: nil)
        }
    }

    private func finish(_ operation: NSDragOperation = []) {
        let pending = onEnd
        onEnd = nil
        activeFiles = nil
        pending?(operation)
    }

    private static func previewImage(for file: CollectedFile) -> NSImage? {
        let renderer = ImageRenderer(content: FileDragLabel(file: file))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        return renderer.nsImage
    }
}

private struct FileDragLabel: View {
    let file: CollectedFile

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: file.location.filePath == nil ? FileIcon.folder : FileIcon.icon(for: file.path))
                .resizable()
                .frame(width: 16, height: 16)
            Text(file.name).lineLimit(1)
            Text(file.formattedSize)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .font(.body)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: 320, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            Color(nsColor: .windowBackgroundColor).opacity(0.92),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
    }
}

private struct FileDragModifier: ViewModifier {
    let files: (CGPoint) -> [CollectedFile]
    let exportsFileURLs: Bool
    let onBegin: ([CollectedFile]) -> Void
    let onEnd: (NSDragOperation) -> Void

    @State private var isDragging = false

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 4)
                .onChanged { value in
                    guard !isDragging else { return }
                    isDragging = true
                    let payload = files(value.startLocation)
                    guard !payload.isEmpty else { return }
                    onBegin(payload)
                    let dragging = $isDragging
                    let started = FileDragSource.shared.begin(
                        payload, exportsFileURLs: exportsFileURLs
                    ) { operation in
                        dragging.wrappedValue = false
                        onEnd(operation)
                    }
                    if !started { onEnd([]) }
                }
                .onEnded { _ in isDragging = false }
        )
    }
}

extension View {
    func fileDrag(
        _ files: @escaping (CGPoint) -> [CollectedFile],
        exportsFileURLs: Bool = true,
        onBegin: @escaping ([CollectedFile]) -> Void = { _ in },
        onEnd: @escaping (NSDragOperation) -> Void = { _ in }
    ) -> some View {
        modifier(FileDragModifier(
            files: files, exportsFileURLs: exportsFileURLs, onBegin: onBegin, onEnd: onEnd
        ))
    }
}

/// Accepts drops from OpenDisk's active drag session.
///
/// The registered pasteboard types allow AppKit to deliver drag events. The file list
/// comes from ``FileDragSource`` so an external drag cannot supply Collector targets.
struct InAppFileDropTarget: NSViewRepresentable {
    let onTargetChange: (Bool) -> Void
    let perform: ([CollectedFile], CGPoint) -> Bool

    func makeNSView(context: Context) -> InAppFileDropView {
        let view = InAppFileDropView()
        view.registerForDraggedTypes([.fileURL, .collectedFile])
        return view
    }

    func updateNSView(_ view: InAppFileDropView, context: Context) {
        view.onTargetChange = onTargetChange
        view.perform = perform
    }
}

final class InAppFileDropView: NSView {
    var onTargetChange: (Bool) -> Void = { _ in }
    var perform: ([CollectedFile], CGPoint) -> Bool = { _, _ in false }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard FileDragSource.shared.activeFiles != nil else { return [] }
        onTargetChange(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        FileDragSource.shared.activeFiles != nil ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onTargetChange(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onTargetChange(false)
        guard let files = FileDragSource.shared.activeFiles else { return false }
        return perform(files, convert(sender.draggingLocation, from: nil))
    }
}
