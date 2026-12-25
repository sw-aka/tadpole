import AppKit
import Combine
import SwiftUI
import TadpoleCore

/// Holds the small box in a screen corner. It never takes the keyboard focus.
@MainActor
final class BoxPanel {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    /// The first click on the box must reach its buttons although the app is not active.
    private final class HostingView<Content: View>: NSHostingView<Content> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    let panel: NSPanel
    private let box: BoxModel
    private let settings: AppSettings
    private let pointer = BoxPointer()
    private var leaving: Task<Void, Never>?
    private var screens: AnyCancellable?
    // The panel is larger than the box. Its empty part is transparent and lets clicks through.
    static let size = NSSize(width: 372, height: 190)

    init(box: BoxModel, settings: AppSettings, onCopy: @escaping () -> Void = {}, onClose: @escaping () -> Void) {
        self.box = box
        self.settings = settings
        box.measure = BoxFont.width
        panel = Panel(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.title = "Tadpole recording"
        let view = HostingView(rootView: BoxView(box: box, settings: settings, pointer: pointer, onCopy: onCopy, onClose: onClose))
        panel.contentView = view
        pointer.onHold = { [weak box] in box?.isHeld = $0 }
        pointer.locateCopy = { [weak self] in
            guard let self, self.panel.isVisible,
                  let button = box.face(showsWords: settings.showsWords)?.copyFrame(settings.corner, in: Self.size) else { return false }
            return button.contains(self.panel.mouseLocationOutsideOfEventStream)
        }
        pointer.locate = { [weak self] in
            guard let self, self.panel.isVisible, let size = box.face(showsWords: settings.showsWords)?.size else { return false }
            return BoxFace.frame(size, settings.corner, in: Self.size).contains(self.panel.mouseLocationOutsideOfEventStream)
        }
        screens = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in MainActor.assumeIsolated { self?.screensChanged() } }
        // SwiftUI only notices the pointer in the active app, and this one never is.
        view.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: pointer))
    }

    func update(_ mode: BoxModel.Mode) {
        guard mode != .hidden else {
            guard panel.isVisible, leaving == nil else { return }
            // The window goes when the box has faded out, so that it uses nothing.
            leaving = Task {
                try? await Task.sleep(for: .seconds(BoxMotion.leave.seconds + 0.05))
                guard !Task.isCancelled else { return }
                panel.orderOut(nil)
                leaving = nil
            }
            return
        }
        // Stay where the box is while it is visible, also when the user changes screens.
        if !panel.isVisible || leaving != nil { place() }
        leaving?.cancel()
        leaving = nil
        panel.orderFrontRegardless()
        if let text = Self.announcement(mode), NSWorkspace.shared.isVoiceOverEnabled {
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: text, .priority: Self.priority.rawValue])
        }
    }

    /// Not high. Apple says about that level that nothing can interrupt it once it has started, so a message would go on
    /// into the next recording. An app cannot end its own announcement.
    static let priority = NSAccessibilityPriorityLevel.medium

    /// What VoiceOver says. Nothing while the microphone is on, because it would hear that. The start and the stop have sounds.
    static func announcement(_ mode: BoxModel.Mode) -> String? {
        switch mode {
        case .hidden, .recording, .processing: nil
        case .pasted: "Pasted"
        case .copied: "Copied"
        case .message(let message): message.text + (message.copy == nil ? "" : " Copy button in the box.")
        }
    }

    /// In its corner of a screen, without the menu bar and the Dock.
    static func frame(_ corner: BoxCorner, in area: NSRect) -> NSRect {
        NSRect(x: corner.isLeft ? area.minX : area.maxX - size.width, y: corner.isTop ? area.maxY - size.height : area.minY, width: size.width, height: size.height)
    }

    /// Whether the box is still in its corner of one of the screens.
    static func fits(_ frame: NSRect, _ corner: BoxCorner, in areas: [NSRect]) -> Bool {
        areas.contains { Self.frame(corner, in: $0) == frame }
    }

    /// A display was unplugged or got another size, or the Dock came or moved.
    private func screensChanged() {
        guard panel.isVisible, !Self.fits(panel.frame, settings.corner, in: NSScreen.screens.map(\.visibleFrame)) else { return }
        place()
    }

    func place() {
        guard let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        panel.setFrame(Self.frame(settings.corner, in: area), display: true)
        // The box may have moved away under a pointer that rests, which sends no event.
        pointer.update()
    }
}

/// Whether the pointer is over the box.
@MainActor
final class BoxPointer: NSResponder, ObservableObject {
    @Published private(set) var isInside = false
    @Published private(set) var isOverCopy = false
    var locate: () -> Bool = { false }
    var locateCopy: () -> Bool = { false }
    /// The user moved the pointer onto the box, or away. One that already rested there says nothing.
    var onHold: (Bool) -> Void = { _ in }

    /// Also when the box changes its size under a pointer that rests.
    func update() {
        let now = locate()
        if now != isInside { isInside = now }
        if !now { onHold(false) }
        let isOver = now && locateCopy()
        if isOver != isOverCopy { isOverCopy = isOver }
    }

    override func mouseEntered(with event: NSEvent) { update() }
    override func mouseMoved(with event: NSEvent) {
        update()
        if isInside { onHold(true) }
    }
    override func mouseExited(with event: NSEvent) {
        if isInside { isInside = false }
        if isOverCopy { isOverCopy = false }
        onHold(false)
    }
}

extension BoxFont {
    /// Kept, not made for each word: on a very busy Mac, a font that was just made is sometimes drawn as Helvetica.
    @MainActor private static let wordsFont = NSFont.systemFont(ofSize: 14)
    @MainActor private static let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
    @MainActor private static let titleFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
    @MainActor private static let detailFont = NSFont.systemFont(ofSize: 13)

    @MainActor var font: NSFont {
        switch self {
        case .words: return Self.wordsFont
        case .label: return Self.labelFont
        case .title: return Self.titleFont
        case .detail: return Self.detailFont
        }
    }

    @MainActor static func width(_ text: String, _ font: BoxFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font.font]).width
    }
}
