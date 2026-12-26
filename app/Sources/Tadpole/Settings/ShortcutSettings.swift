import AppKit
import SwiftUI
import TadpoleCore

struct ShortcutSettings: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var hotKeys: HotKeys
    @ObservedObject var chooser: ShortcutChooser
    @ObservedObject var key: DictationKey
    var announce: (String) -> Void = { _ in }

    private var usesKey: Bool { ShortcutChooser.choice(settings.hotKey, key.state) == .dictationKey }

    var body: some View {
        LabeledContent("Shortcut") { ShortcutButton(settings: settings, hotKeys: hotKeys, chooser: chooser, usesKey: usesKey, announce: announce) }
        if let problem = hotKeys.problem ?? hotKeys.clash { Problem(problem) }
        Toggle(isOn: Binding(get: { usesKey }, set: { on in Task { await on ? chooser.choose(.dictationKey) : chooser.leaveDictationKey() } })) {
            Text("Use the Dictation key")
            Text(ShortcutChooser.explanation(key.state))
        }
        .disabled(chooser.isWorking || (key.state == .taken && !usesKey))
        .task { await chooser.refresh() }
        if case .failed(let message) = key.state { Problem(message) }
        if let problem = chooser.problem { Problem(problem) }
        Toggle(isOn: $settings.holdToTalk) {
            Text("Hold to talk")
            Text("Hold the shortcut while you talk, and let go to stop. A short press still starts and stops.")
        }
    }
}

/// Click, then press the new key. Function keys work alone; other keys need Command, Option or Control.
private struct ShortcutButton: View {
    @ObservedObject var settings: AppSettings
    let hotKeys: HotKeys
    @ObservedObject var chooser: ShortcutChooser
    let usesKey: Bool
    let announce: (String) -> Void
    @State private var monitor: Any?
    @State private var hint: String?

    private var name: String { usesKey ? "Dictation key" : KeyNames.name(settings.hotKey) }
    private var spoken: String { usesKey ? "Dictation key" : KeyNames.spoken(settings.hotKey) }
    private var title: String { monitor == nil ? name : "Press a key" }

    var body: some View {
        HStack(spacing: 8) {
            if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
            Button(title) { monitor == nil ? begin() : end() }
                .accessibilityLabel(monitor == nil ? "\(spoken). Change the shortcut" : "Press a key")
        }
        // A key picked meanwhile would be lost.
        .disabled(chooser.isWorking)
        .onDisappear { if monitor != nil { end() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in if monitor != nil { end() } }
    }

    private func begin() {
        hotKeys.suspend()
        hint = "Escape keeps \(name)"
        announce("Press the new shortcut. Escape keeps \(spoken).")
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let key = HotKey(keyCode: UInt32(event.keyCode), modifiers: KeyNames.modifiers(event.modifierFlags))
            if key == .escape { end(); return nil }
            let command = KeyNames.modifiers(event.modifierFlags.subtracting(.shift))
            guard command != 0 || KeyNames.isFunctionKey(Int(event.keyCode)) else {
                refuse("Add Command, Option or Control")
                return nil
            }
            guard !KeyNames.isPaste(key) else {
                refuse("Tadpole needs \(KeyNames.name(key)) to paste")
                return nil
            }
            end(resume: key == settings.hotKey)
            if key != settings.hotKey { Task { await chooser.use(key) } }
            return nil
        }
    }

    /// VoiceOver does not notice a text next to the button.
    private func refuse(_ reason: String) {
        hint = reason
        announce(reason)
    }

    private func end(resume: Bool = true) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        hint = nil
        if resume { hotKeys.resume() }
    }
}
