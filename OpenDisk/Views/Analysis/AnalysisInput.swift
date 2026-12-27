import AppKit
import QuickLookUI
import SwiftUI

struct AnalysisInput: ViewModifier {
    let searchPresented: Binding<Bool>
    let searchActive: () -> Bool
    let isPreviewing: () -> Bool
    let canGoBack: () -> Bool
    let canGoForward: () -> Bool
    let goBack: () -> Void
    let goForward: () -> Void
    let perform: (KeyBindingStore.Match) -> Void

    @State private var keyMonitor: Any?
    @State private var navigationMonitor: Any?
    @State private var windowNumber: Int?
    @State private var keyBindings = KeyBindingStore.shared

    func body(content: Content) -> some View {
        content
            .background(WindowNumberReader { windowNumber = $0 })
            .background {
                ForEach(KeyAction.allCases) { action in
                    if let combo = keyBindings.combo(for: action), let shortcut = combo.systemShortcut {
                        Button(action.title) { performShortcut(action) }
                            .keyboardShortcut(shortcut)
                            .disabled(searchPresented.wrappedValue)
                            .opacity(0)
                            .accessibilityHidden(true)
                            .id(combo)
                    }
                }
            }
            .onAppear {
                if keyMonitor == nil {
                    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                        handleKey(event)
                    }
                }
                if navigationMonitor == nil {
                    navigationMonitor = NSEvent.addLocalMonitorForEvents(
                        matching: [.otherMouseUp, .swipe, .scrollWheel]
                    ) { event in
                        handleNavigationEvent(event)
                    }
                }
            }
            .onDisappear {
                if let keyMonitor {
                    NSEvent.removeMonitor(keyMonitor)
                    self.keyMonitor = nil
                }
                if let navigationMonitor {
                    NSEvent.removeMonitor(navigationMonitor)
                    self.navigationMonitor = nil
                }
            }
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard !event.isARepeat || isRepeatable(event) else { return event }
        if event.window?.firstResponder is NSTextView { return event }
        let inPreviewPanel = event.window is QLPreviewPanel
        if inPreviewPanel {
            guard isPreviewing(), keyMatchesQuickLook(event) else { return event }
        } else if event.windowNumber != windowNumber {
            return event
        }
        guard let match = keyBindings.match(event, includingSystemHandled: inPreviewPanel) else {
            return event
        }
        perform(match)
        return nil
    }

    private func performShortcut(_ action: KeyAction) {
        let isRepeat = NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.isARepeat == true
        guard !isRepeat || action == .moveDown || action == .moveUp else { return }
        perform(KeyBindingStore.Match(action: action, extendsSelection: false))
    }

    private func isRepeatable(_ event: NSEvent) -> Bool {
        guard let match = keyBindings.match(event) else { return false }
        return match.action == .moveDown || match.action == .moveUp
    }

    private func keyMatchesQuickLook(_ event: NSEvent) -> Bool {
        keyBindings.match(event)?.action == .quickLook
    }

    private func handleNavigationEvent(_ event: NSEvent) -> NSEvent? {
        guard event.windowNumber == windowNumber, !searchActive() else { return event }
        switch event.type {
        case .otherMouseUp:
            switch event.buttonNumber {
            case 3: goBack()
            case 4: goForward()
            default: return event
            }
            return nil
        case .swipe:
            if event.deltaX > 0 {
                goBack()
            } else if event.deltaX < 0 {
                goForward()
            } else {
                return event
            }
            return nil
        case .scrollWheel:
            return trackTwoFingerSwipe(event) ? nil : event
        default:
            return event
        }
    }

    private func trackTwoFingerSwipe(_ event: NSEvent) -> Bool {
        guard NSEvent.isSwipeTrackingFromScrollEventsEnabled,
              event.phase == .began, event.hasPreciseScrollingDeltas,
              abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        else { return false }
        let canGoBack = canGoBack()
        let canGoForward = canGoForward()
        if event.scrollingDeltaX > 0 ? !canGoBack : !canGoForward { return false }
        var handled = false
        event.trackSwipeEvent(
            options: [.lockDirection, .clampGestureAmount],
            dampenAmountThresholdMin: canGoForward ? -1 : 0,
            max: canGoBack ? 1 : 0
        ) { amount, phase, _, _ in
            guard phase == .ended, !handled else { return }
            handled = true
            MainActor.assumeIsolated {
                if amount > 0 { goBack() } else if amount < 0 { goForward() }
            }
        }
        return true
    }
}

private struct WindowNumberReader: NSViewRepresentable {
    let onChange: (Int?) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onChange = onChange
    }

    final class ReaderView: NSView {
        var onChange: ((Int?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let number = window?.windowNumber
            DispatchQueue.main.async { [weak self] in
                self?.onChange?(number)
            }
        }
    }
}

private extension KeyCombo {
    var systemShortcut: KeyboardShortcut? {
        guard let key = systemKey else { return nil }
        var flags: EventModifiers = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return KeyboardShortcut(KeyEquivalent(key), modifiers: flags)
    }
}
