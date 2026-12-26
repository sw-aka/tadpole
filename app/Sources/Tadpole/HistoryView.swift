import AppKit
import SwiftUI
import TadpoleCore

struct HistoryView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var history: HistoryModel
    @ObservedObject var center: DictationCenter
    @ObservedObject var settings: AppSettings
    @State private var toDelete: UUID?
    @State private var asksForDamaged = false
    @FocusState private var isListFocused: Bool

    var body: some View {
        Group {
            if history.hasNothing { Welcome(model: model) } else { recordings }
        }
        .onChange(of: history.entries.first?.id, initial: true) { old, new in
            // Follow new recordings as long as the newest one was selected.
            if history.selection == nil || history.selection == old { history.selection = new }
        }
        .confirmationDialog("Delete this recording?", isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }), presenting: toDelete) { id in
            Button("Delete", role: .destructive) {
                // It may have become busy while the question was open.
                guard canDelete(id) else { return }
                model.delete(id)
                // The button that asked is gone with its recording, and the keyboard would start again at the sidebar.
                isListFocused = true
            }
        } message: { _ in Text("Its text and audio are removed. This cannot be undone.") }
    }

    private func entry(_ id: UUID?) -> HistoryEntry? { history.entries.first { $0.id == id } }
    private func canDelete(_ id: UUID?) -> Bool { entry(id).map { !center.isBusy($0) } ?? false }
    private func askToDelete(_ id: UUID?) { if canDelete(id) { toDelete = id } }

    private var recordings: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                SearchField(text: $history.search, wantsFocus: $history.wantsSearch).padding(10)
                Divider()
                ForEach([history.deleteProblem, history.problem].compactMap { $0 }, id: \.self) { text in
                    Problem(text).frame(maxWidth: .infinity, alignment: .leading).padding(10).background(.orange.opacity(0.1))
                    Divider()
                }
                if let damage = history.damage {
                    VStack(alignment: .leading, spacing: 8) {
                        Problem(damage)
                        Button("Delete old history") { asksForDamaged = true }
                            .confirmationDialog("Delete the old history?", isPresented: $asksForDamaged) {
                                Button("Delete", role: .destructive) { history.deleteDamaged() }
                            } message: { Text("Every damaged history that Tadpole kept is deleted with its texts. This cannot be undone.") }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10).background(.orange.opacity(0.1))
                    Divider()
                }
                if history.entries.isEmpty { emptyList } else { list }
            }
            .frame(width: 300)
            Divider()
            if let entry = history.entries.first(where: { $0.id == history.selection }) {
                EntryView(entry: entry, history: history, center: center, player: model.player, settings: settings, announce: model.announce) { askToDelete(entry.id) }.id(entry.id)
            } else {
                Text(history.entries.isEmpty ? "" : "Select a recording").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var list: some View {
        List(history.entries, selection: $history.selection) { entry in
            EntryRow(entry: entry, progress: center.retranscribing[entry.id]).tag(entry.id)
        }
        .listStyle(.inset)
        .focused($isListFocused)
        .background(ListFocus())
        .onDeleteCommand { askToDelete(history.selection) }
        .onCopyCommand { entry(history.selection)?.text.map { [NSItemProvider(object: $0 as NSString)] } ?? [] }
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let entry = entry(ids.first) {
                Button("Copy") { SystemClipboard.shared.write(entry.text ?? "") }.disabled((entry.text ?? "").isEmpty)
                Button(model.player.playing == entry.id ? "Stop" : "Play") {
                    // Its page shows the position, or why it cannot be played.
                    history.selection = entry.id
                    model.player.toggle(entry.id, history.audioURL(entry.id))
                }
                    .disabled(!entry.hasAudio || entry.status == .recording)
                Button(entry.status == .done ? "Transcribe again" : "Transcribe") { center.retranscribe(entry.id) }.disabled(!entry.hasAudio || center.isBusy(entry))
                Divider()
                Button("Delete", role: .destructive) { askToDelete(entry.id) }.disabled(center.isBusy(entry))
            }
        }
    }

    private var emptyList: some View {
        VStack(spacing: 6) {
            if history.problem != nil {
                EmptyView()
            } else if !history.searched.isEmpty {
                Text("No results").font(.headline)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Before the first recording, a list has nothing to say.
struct Welcome: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var permissions: Permissions
    @ObservedObject private var engines: Engines
    @ObservedObject private var settings: AppSettings
    @ObservedObject private var key: DictationKey
    init(model: AppModel) { self.model = model; permissions = model.permissions; engines = model.engines; settings = model.settings; key = model.dictationKey }

    var body: some View {
        ContentUnavailableView {
            Label("No recordings yet", systemImage: "waveform")
        } description: {
            Text(text)
        } actions: {
            if model.needsSetup { Button("Finish setup") { model.page = .setup } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in permissions.refresh() }
    }

    static func howTo(_ shortcut: String, holds: Bool) -> String {
        holds ? "Hold \(shortcut) in any app and talk. Let go to stop. Or press it once to start and again to stop."
            : "Press \(shortcut) in any app and talk. Press it again to stop."
    }

    private var text: String {
        if model.needsSetup { return "Tadpole is not set up completely." }
        if engines.speech != .ready { return "The speech model is not here yet. Until then, recordings are only saved." }
        return Self.howTo(model.spokenShortcut, holds: settings.holdToTalk)
    }
}

private struct SearchField: NSViewRepresentable {
    @Binding var text: String
    @Binding var wantsFocus: Bool

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search"
        field.sendsSearchStringImmediately = true
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:))
        field.delegate = context.coordinator
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != text { field.stringValue = text }
        guard wantsFocus else { return }
        // A new field gets its window after this.
        DispatchQueue.main.async {
            field.window?.makeFirstResponder(field)
            wantsFocus = false
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        let text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        @objc func changed(_ field: NSSearchField) { text.wrappedValue = field.stringValue }

        /// The down arrow goes on to what was found.
        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.moveDown(_:)) else { return false }
            var area = control.superview
            while let view = area {
                if let list = Self.list(in: view) { return control.window?.makeFirstResponder(list) ?? false }
                area = view.superview
                // The sidebar is a list too.
                if area is NSSplitView { break }
            }
            return false
        }

        private static func list(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table.numberOfRows > 0 ? table : nil }
            return view.subviews.lazy.compactMap { list(in: $0) }.first
        }
    }
}

extension HistoryEntry {
    /// What to show in place of a text.
    var statusText: String? {
        switch status {
        case .recording: return "Recording"
        case .transcribing: return "Transcribing"
        case .failed: return "Not transcribed"
        case .cancelled: return "Cancelled"
        case .done: return text == nil ? "Text expired" : (text!.isEmpty ? "No speech" : nil)
        }
    }
}

private struct EntryRow: View {
    let entry: HistoryEntry
    let progress: ProgressEstimator?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                if entry.status == .failed { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).imageScale(.small) }
                if entry.status == .recording { Circle().fill(.red).frame(width: 7, height: 7) }
                if let text = entry.text, !text.isEmpty {
                    Text(text.prefix(200)).lineLimit(2)
                } else {
                    Text(entry.statusText ?? "").foregroundStyle(.secondary)
                }
            }
            if entry.status == .transcribing {
                ProgressView(value: progress?.fraction).progressViewStyle(.linear).controlSize(.small)
            }
            HStack(spacing: 4) {
                Text(Format.date(entry.created))
                Spacer(minLength: 0)
                if entry.status != .recording { Text(Format.duration(entry.seconds)).monospacedDigit() }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private extension DictationCenter {
    func isBusy(_ entry: HistoryEntry) -> Bool { entry.status.isActive || retranscribing[entry.id] != nil }
}

/// Symbols differ in height. This keeps all buttons of the row equally high.
private struct ButtonLabel: View {
    let title: String
    let symbol: String
    init(_ title: String, _ symbol: String) { self.title = title; self.symbol = symbol }
    var body: some View { Label(title, systemImage: symbol).frame(height: 16) }
}

private struct EntryView: View {
    let entry: HistoryEntry
    @ObservedObject var history: HistoryModel
    @ObservedObject var center: DictationCenter
    @ObservedObject var player: AudioPlayer
    @ObservedObject var settings: AppSettings
    let announce: (String) -> Void
    let delete: () -> Void
    @State private var copied = false

    private var isBusy: Bool { center.isBusy(entry) }
    private var hasText: Bool { !(entry.text ?? "").isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(Format.date(entry.created)).font(.headline)
                    Spacer()
                    if entry.status != .recording { Text(Format.duration(entry.seconds)).monospacedDigit().foregroundStyle(.secondary) }
                }
                // The smallest window has no room for all words.
                ViewThatFits(in: .horizontal) {
                    buttons.labelStyle(.titleAndIcon)
                    buttons.labelStyle(.iconOnly)
                }
                if player.playing == entry.id { ProgressView(value: player.position).controlSize(.small).accessibilityLabel("Position in the recording") }
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach([player.failed == entry.id ? AudioPlayer.problem : nil,
                             entry.remark.map { $0 + "." }, entry.problem].compactMap { $0 }, id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                            .font(.callout).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                    }
                    if entry.status == .transcribing { progress }
                    if hasText {
                        Text(entry.text!).textSelection(.enabled).lineSpacing(3)
                            // Longer lines are hard to read. A wide window has room for more.
                            .frame(maxWidth: 680, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
                    } else if !entry.status.isActive, entry.problem == nil {
                        Text(entry.statusText ?? "").foregroundStyle(.secondary)
                    }
                }
                .padding(16)
            }
            Divider()
            Text(expiry).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            Button { copy() } label: { ButtonLabel(copied ? "Copied" : "Copy", copied ? "checkmark" : "doc.on.doc").labelStyle(.titleAndIcon) }.disabled(!hasText)
            Button { player.toggle(entry.id, history.audioURL(entry.id)) } label: {
                ButtonLabel(player.playing == entry.id ? "Stop" : "Play", player.playing == entry.id ? "stop.fill" : "play.fill")
            }
            .disabled(!entry.hasAudio || entry.status == .recording).help(player.playing == entry.id ? "Stop" : "Play the recording")
            Button { center.retranscribe(entry.id) } label: {
                ButtonLabel(entry.status == .done ? "Transcribe again" : "Transcribe", "arrow.clockwise")
            }
            .disabled(!entry.hasAudio || isBusy).help(entry.status == .done ? "Transcribe again" : "Transcribe")
            Spacer(minLength: 0)
            Button(action: delete) { Image(systemName: "trash").frame(height: 16) }
                .disabled(isBusy).help("Delete").accessibilityLabel("Delete")
        }
    }

    private var progress: some View {
        let state = center.retranscribing[entry.id]
        return VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: state?.fraction).accessibilityLabel("Transcribing")
            Text(ProgressEstimator.text(secondsLeft: state?.secondsLeft) ?? "Transcribing").font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private var expiry: String {
        let text = hasText ? Format.timeLeft(until: entry.ended.addingTimeInterval(Double(settings.retention.textDays) * 86400)) : nil
        let audio = entry.hasAudio ? Format.timeLeft(until: entry.ended.addingTimeInterval(Double(settings.retention.audioHours) * 3600)) : nil
        switch (text, audio) {
        case (let text?, let audio?): return "Text is deleted \(text), audio \(audio)."
        case (let text?, nil): return "Text is deleted \(text), audio is already deleted."
        case (nil, let audio?): return "Audio is deleted \(audio)."
        case (nil, nil): return "Nothing is stored."
        }
    }

    private func copy() {
        SystemClipboard.shared.write(entry.text ?? "")
        copied = true
        announce("Copied")
        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
    }
}
