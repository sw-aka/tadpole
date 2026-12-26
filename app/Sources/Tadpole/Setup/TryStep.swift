import SwiftUI
import TadpoleCore

/// What still stands between the user and the first dictation.
enum TryState: Equatable {
    case noMicrophone, noSpeech, waiting, stopped, failed(String), noPasting, ready, worked

    init(microphone: Permissions.State, canPaste: Bool, preferred: Engines.Place?, local: Engines.LocalState, model: ModelStore.State, typed: String, lastText: String?) {
        if let last = lastText?.trimmingCharacters(in: .whitespacesAndNewlines), !last.isEmpty, typed.contains(last) { self = .worked }
        else if microphone != .granted { self = .noMicrophone }
        else if preferred == .server { self = canPaste ? .ready : .noPasting }
        else if model == .missing { self = .noSpeech }
        else if case .paused = model { self = .stopped }
        else if case .failed = model { self = .stopped }
        else if model != .ready { self = .waiting }
        else if case .failed(let message) = local { self = .failed(message) }
        else { self = canPaste ? .ready : .noPasting }
    }
}

struct TryStep: View {
    let model: AppModel
    @ObservedObject private var engines: Engines
    @ObservedObject private var models: ModelStore
    @ObservedObject private var permissions: Permissions
    @ObservedObject private var center: DictationCenter
    @ObservedObject private var settings: AppSettings
    @ObservedObject private var hotKeys: HotKeys
    @ObservedObject private var key: DictationKey
    @State private var text: String
    /// The one that the next dictation uses.
    @State private var microphone: String?
    @FocusState private var isFocused: Bool

    init(model: AppModel, text: String = "") {
        self.model = model
        engines = model.engines
        models = model.engines.models
        permissions = model.permissions
        center = model.center
        settings = model.settings
        hotKeys = model.hotKeys
        key = model.dictationKey
        _text = State(initialValue: text)
    }

    private var state: TryState {
        TryState(microphone: permissions.microphone, canPaste: permissions.accessibility == .granted, preferred: engines.preferred, local: engines.local, model: models.state, typed: text, lastText: center.lastText)
    }

    var body: some View {
        VStack(spacing: 20) {
            StepHeading(title: "Try it", text: "Click in the field and press \(model.spokenShortcut).\nSay something, then press it again.")
            TextEditor(text: $text).font(.title3).scrollContentBackground(.hidden).focused($isFocused)
                // Tab leads on to the buttons here. A tab in the text would be of no use.
                .onKeyPress(keys: [.tab, KeyEquivalent("\u{19}")], phases: [.down, .repeat]) { press in
                    let window = NSApp?.currentEvent?.window ?? NSApp?.keyWindow
                    if press.modifiers.contains(.shift) { window?.selectPreviousKeyView(nil) } else { window?.selectNextKeyView(nil) }
                    return .handled
                }
                .padding(12).frame(height: 130)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.15)) }
                .accessibilityLabel("Field to try dictation")
            if permissions.microphone == .granted, let microphone {
                Text("Microphone: \(microphone)").font(.callout).foregroundStyle(.secondary)
            }
            note.font(.callout).frame(minHeight: 40, alignment: .top)
            if let problem = hotKeys.problem ?? hotKeys.clash { Problem(problem) }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(nsImage: Logo.menuBar).accessibilityHidden(true)
                    Text("Tadpole stays in the menu bar. Click this icon there for History and Settings.")
                }
                Divider()
                LoginToggle(loginItem: model.loginItem, usesDictationKey: model.usesDictationKey).toggleStyle(.switch).controlSize(.small)
            }
                .padding(.horizontal, 20).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading).card()
        }
        .onAppear { isFocused = true }
        .task(id: settings.microphone) { await findMicrophone() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await findMicrophone() }
        }
    }

    /// Core Audio can take its time, so it is not asked on the main thread.
    private func findMicrophone() async {
        let choice = settings.microphone
        microphone = await Task.detached { AudioDevice.resolve(choice)?.device.name }.value
    }

    @ViewBuilder private var note: some View {
        switch state {
        case .worked: Label { Text("That worked. It is the same in every app.") } icon: { DoneMark() }
        case .ready: Text("Your words appear here a moment after you stop. Escape cancels a recording.").foregroundStyle(.secondary)
        case .noPasting:
            VStack(spacing: 8) {
                Text("Tadpole is not allowed to paste yet, so a small box offers your words to copy.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Open Permissions") { model.guided.open(.permissions) }
            }
        case .waiting: Text("The speech model is not here yet. You can wait for it, or press Done. Until then, recordings are saved in History.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
        case .stopped: Problem("The download of the speech model has stopped. Until it is here, recordings are saved in History.")
        case .noSpeech:
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    Problem("The speech model is missing.")
                    ModelButton(models: models, action: .download).buttonStyle(.borderedProminent)
                }
                LicenseLine(model: models.model)
            }
        case .noMicrophone:
            HStack(spacing: 12) {
                Problem("Tadpole cannot use the microphone yet.")
                Button(permissions.microphone == .notAsked ? "Allow microphone" : "Open System Settings") { permissions.askForMicrophone() }.buttonStyle(.borderedProminent)
            }
        case .failed(let message): Problem(message)
        }
    }
}
