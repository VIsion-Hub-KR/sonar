import AppKit
import SwiftUI

// Native sheets normally ignore clicks in their parent window. Observe those
// clicks locally so dismissal keeps the sheet's cancel semantics and never
// activates the control behind it. No global event monitor or permission.
private struct SheetOutsideClickMonitor: NSViewRepresentable {
    var enabled: Bool
    var dismiss: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.enabled = enabled
        view.dismiss = dismiss
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.enabled = enabled
        view.dismiss = dismiss
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.stopMonitoring()
    }

    final class MonitorView: NSView {
        var enabled = true
        var dismiss: (() -> Void)?
        private var monitor: Any?
        private var dismissing = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            dismissing = false
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let self, self.enabled, !self.dismissing,
                      let sheet = self.window, let parent = sheet.sheetParent,
                      parent.attachedSheet === sheet,
                      let eventWindow = event.window,
                      eventWindow === parent || eventWindow === sheet,
                      let content = parent.contentView else { return event }
                let point = eventWindow.convertPoint(toScreen: event.locationInWindow)
                let parentContent = parent.convertToScreen(content.convert(content.bounds, to: nil))
                guard parentContent.contains(point), !sheet.frame.contains(point) else { return event }
                self.dismissing = true
                let dismiss = self.dismiss
                DispatchQueue.main.async { dismiss?() }
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit { stopMonitoring() }
    }
}

extension View {
    func dismissSheetOnOutsideClick(enabled: Bool = true, perform dismiss: @escaping () -> Void) -> some View {
        background(SheetOutsideClickMonitor(enabled: enabled, dismiss: dismiss).frame(width: 0, height: 0))
    }
}
