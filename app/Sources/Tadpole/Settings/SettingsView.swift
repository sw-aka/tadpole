import AppKit
import ServiceManagement
import SwiftUI
import TadpoleCore

struct SettingsView: View {
    let model: AppModel
    @ObservedObject private var settings: AppSettings
    @ObservedObject private var loginItem: LoginItem
    @ObservedObject private var key: DictationKey
    @State private var microphones: [AudioDevice] = []
    init(model: AppModel) { self.model = model; settings = model.settings; loginItem = model.loginItem; key = model.dictationKey }

    var body: some View {
        Form {
            Section("Dictation") {
                ShortcutSettings(settings: settings, hotKeys: model.hotKeys, chooser: model.shortcut, key: model.dictationKey, announce: model.announce)
                Picker("Microphone", selection: $settings.microphone) {
                    Text(Self.builtInTitle(microphones)).tag(MicrophoneChoice.builtIn)
                    Text("System default").tag(MicrophoneChoice.systemDefault)
                    let others = microphones.filter { !$0.isBuiltIn }
                    if !others.isEmpty { Divider() }
                    ForEach(others) { Text($0.name).tag(MicrophoneChoice.device($0.uid)) }
                    if case .device(let uid) = settings.microphone, !others.contains(where: { $0.uid == uid }) {
                        Text("Not connected, another one is used").tag(settings.microphone)
                    }
                }
                Picker("Position of the recording box", selection: $settings.corner) {
                    ForEach(BoxCorner.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Toggle("Show words while I talk", isOn: $settings.showsWords)
                Toggle("Sounds", isOn: $settings.sounds)
                NumberRow(title: "If pasting fails, offer Copy for", unit: "seconds", number: model.copySeconds)
            }
            WordsSection(settings: settings, announce: model.announce)
            Section {
                NumberRow(title: "Keep text", unit: "days", number: model.textDays)
                NumberRow(title: "Keep audio", unit: "hours", number: model.audioHours)
            } header: { Text("History") } footer: {
                Footnote("A failed recording has no text, so it is deleted together with its audio.")
            }
            Section("App") {
                LoginToggle(loginItem: loginItem, usesDictationKey: model.usesDictationKey)
            }
            UpdatesSection(updates: model.updates)
            AboutSection(version: model.updates.version)
        }
        .formStyle(.grouped)
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    /// A Mac mini has no microphone of its own, and this choice uses the best one that is there. Empty means not known yet.
    static func builtInTitle(_ microphones: [AudioDevice]) -> String {
        microphones.isEmpty || microphones.contains(where: \.isBuiltIn) ? "Built-in" : "Automatic"
    }

    /// Core Audio can take its time, so it is not asked on the main thread.
    private func refresh() {
        loginItem.refresh()
        Task { microphones = await Task.detached { AudioDevice.inputs() }.value }
    }
}

struct LoginToggle: View {
    @ObservedObject var loginItem: LoginItem
    /// The key keeps its new meaning after a restart, also without Tadpole.
    var usesDictationKey = false

    var body: some View {
        Toggle(isOn: Binding(get: { [.enabled, .requiresApproval].contains(loginItem.status) }, set: loginItem.set)) {
            // Outside of a form, the switch would stick to the text.
            Text("Launch at login").frame(maxWidth: .infinity, alignment: .leading)
            Text(usesDictationKey ? "Recommended. While Tadpole is not running, the Dictation key does nothing."
                : "Your shortcut then also works after a restart.").font(.callout).foregroundStyle(.secondary)
        }
        if loginItem.status == .requiresApproval {
            LabeledContent("Allow Tadpole in Login Items to finish.") {
                Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
            }
        }
        if let problem = loginItem.problem { Problem(problem) }
    }
}
