import AppKit
import SwiftUI

/// Goes behind a list. A click into a row selects it, but macOS 27 does not always give the list the keyboard:
/// the row stays grey and the arrow keys do nothing.
struct ListFocus: NSViewRepresentable {
    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ view: Area, context: Context) {}

    final class Area: NSView {
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                // After the click itself, which may move the keyboard elsewhere.
                if let self, event.window === self.window { DispatchQueue.main.async { self.focus(event.locationInWindow) } }
                return event
            }
        }

        /// Gives the keyboard to the list under this point of the window, if it is the one in front of this view.
        func focus(_ point: NSPoint) {
            guard let window, bounds.contains(convert(point, from: nil)), let frame = window.contentView?.superview else { return }
            var next = frame.hitTest(frame.convert(point, from: nil))
            while let view = next, !(view is NSTableView) { next = view.superview }
            if let next, window.firstResponder !== next { window.makeFirstResponder(next) }
        }
    }
}
