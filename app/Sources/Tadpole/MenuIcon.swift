import AppKit
import Combine
import TadpoleCore

/// Keeps the picture in the menu bar right. It only moves while there is a voice or a text is being made.
@MainActor
final class MenuIcon {
    static let framesPerSecond = 15.0

    private let button: NSButton
    private let state: () -> MenuIconState
    private let reducesMotion: () -> Bool
    private var shown: MenuIconState?
    private var bars = VoiceBars()
    private var step = 0
    private var timer: Timer?
    private var bag = Set<AnyCancellable>()

    var isAnimatingDots: Bool { timer != nil }

    init(button: NSButton, voice: VoiceMeter, reducesMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
         state: @escaping () -> MenuIconState) {
        self.button = button
        self.state = state
        self.reducesMotion = reducesMotion
        voice.$line.map(\.amplitude).throttle(for: .seconds(1 / Self.framesPerSecond), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] amplitude in MainActor.assumeIsolated { self?.hear(amplitude) } }.store(in: &bag)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in MainActor.assumeIsolated { self?.show() } }.store(in: &bag)
        show()
    }

    /// The state may have changed.
    func update() {
        if state() != shown { show() }
    }

    private func show() {
        let state = state()
        shown = state
        timer?.invalidate()
        timer = nil
        switch state {
        case .idle: button.image = Logo.menuBar
        case .problem:
            let image = NSImage(systemSymbolName: "waveform.badge.exclamationmark", accessibilityDescription: state.label)
            image?.isTemplate = true
            button.image = image
        case .recording:
            bars = VoiceBars()
            button.image = Logo.recording(reducesMotion() ? .still : bars)
        case .transcribing, .finishing:
            button.image = Logo.transcribing(step: nil)
            if !reducesMotion() { moveDots() }
        }
        button.setAccessibilityLabel(state.label)
    }

    private func hear(_ amplitude: Double) {
        guard shown == .recording, !reducesMotion() else { return }
        let old = bars.heights
        bars.follow(amplitude)
        if bars.heights != old { button.image = Logo.recording(bars) }
    }

    private func moveDots() {
        step = 0
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.button.image = Logo.transcribing(step: self.step)
                self.step = (self.step + 1) % Logo.dotSteps
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}
