import SwiftUI
import TadpoleCore

/// One row in Settings, because the list can get long.
struct WordsSection: View {
    @ObservedObject var settings: AppSettings
    let announce: @MainActor (String) -> Void
    @State private var isOpen = false

    var body: some View {
        Section("Words") {
            LabeledContent {
                Button(settings.words.isEmpty ? "Add words" : "Edit words") { isOpen = true }
            } label: {
                Text("Correct names and brands")
                Text(Self.summary(settings.words)).font(.callout).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $isOpen) { WordsEditor(settings: settings, announce: announce) }
    }

    static func summary(_ words: [WordList.Entry]) -> String {
        let count = words.count - WordList.problems(words).count
        switch count {
        case 0: return "Tadpole writes a name wrong? Tell it the right one."
        case 1: return "1 correction"
        default: return "\(count) corrections"
        }
    }
}

/// Every change counts at once, so there is nothing to save or to cancel.
struct WordsEditor: View {
    @ObservedObject var settings: AppSettings
    let announce: @MainActor (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Field?

    enum Field: Hashable { case heard(UUID), written(UUID) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Words").font(.headline).accessibilityAddTraits(.isHeader)
                Footnote("Tadpole changes these words in every new text. Leave out everyday words, because they change everywhere too. "
                    + "Not sure what Tadpole writes? Dictate the name into the left field.")
            }
            .padding(20)
            Divider()
            if settings.words.isEmpty { example } else { list }
            Divider()
            HStack {
                Button("Add word", action: add).keyboardShortcut("n")
                Spacer()
                // Escape, not Return: Return goes to the next field.
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
        }
        .frame(width: 560, height: 460)
        .onDisappear { if settings.words.contains(where: \.isEmpty) { settings.words.removeAll(where: \.isEmpty) } }
    }

    private var example: some View {
        VStack(spacing: 8) {
            Text("No words yet").font(.title3)
            HStack(spacing: 8) {
                Text("Example: Christian")
                Image(systemName: "arrow.right").imageScale(.small)
                Text("Cristian")
            }
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore).accessibilityLabel("Example: Tadpole writes Christian, and you want Cristian without an h")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var list: some View {
        let problems = WordList.problems(settings.words)
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Tadpole writes").frame(maxWidth: .infinity, alignment: .leading)
                Text("Change to").frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.callout).foregroundStyle(.secondary).padding(.leading, 20).padding(.trailing, 50).padding(.top, 10)
            // Each field says it itself.
            .accessibilityHidden(true)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 8) { ForEach(settings.words) { row($0, problems[$0.id]) } }.padding(.horizontal, 20).padding(.vertical, 10)
                }
                .onChange(of: settings.words.last?.id) { if let last = settings.words.last, last.isEmpty { scroll.scrollTo(last.id) } }
            }
        }
    }

    private func row(_ entry: WordList.Entry, _ problem: WordList.Problem?) -> some View {
        // Nobody has both sides from the start.
        let isTyping = focus == .heard(entry.id) || focus == .written(entry.id)
        let hint = problem == .incomplete && (isTyping || entry.isEmpty) ? nil : problem?.message
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                TextField("Tadpole writes", text: binding(entry.id, \.heard)).focused($focus, equals: .heard(entry.id))
                    .accessibilityHint(hint ?? "").onSubmit { focus = .written(entry.id) }
                TextField("Change to", text: binding(entry.id, \.written)).focused($focus, equals: .written(entry.id))
                    .accessibilityLabel(entry.heard.isEmpty ? "Change to" : "Change \(entry.heard) to").accessibilityHint(hint ?? "").onSubmit { next(after: entry.id) }
                Button { remove(entry.id) } label: { Image(systemName: "minus.circle").frame(width: 20, height: 20).contentShape(Rectangle()) }
                    .buttonStyle(.borderless).help("Remove").accessibilityLabel(entry.heard.isEmpty ? "Remove" : "Remove \(entry.heard)")
            }
            .labelsHidden().textFieldStyle(.roundedBorder).autocorrectionDisabled()
            if let hint { Problem(hint) }
        }
    }

    /// By its id and not by its place, which is wrong for a moment when a row is removed.
    private func binding(_ id: UUID, _ side: WritableKeyPath<WordList.Entry, String>) -> Binding<String> {
        Binding(get: { settings.words.first { $0.id == id }?[keyPath: side] ?? "" }, set: { text in
            guard let place = settings.words.firstIndex(where: { $0.id == id }), settings.words[place][keyPath: side] != text else { return }
            settings.words[place][keyPath: side] = text
        })
    }

    private func add() {
        if settings.words.last?.isEmpty != true { settings.words.append(.init()) }
        guard let id = settings.words.last?.id else { return }
        // The field has to be there first.
        DispatchQueue.main.async { focus = .heard(id) }
    }

    private func next(after id: UUID) {
        guard let place = settings.words.firstIndex(where: { $0.id == id }) else { return }
        if place + 1 < settings.words.count { focus = .heard(settings.words[place + 1].id) } else if !settings.words[place].isEmpty { add() }
    }

    private func remove(_ id: UUID) {
        guard let place = settings.words.firstIndex(where: { $0.id == id }) else { return }
        focus = nil
        settings.words.remove(at: place)
        announce("Removed")
        // The button is gone, and the keyboard would start again at the top.
        guard let next = settings.words[place...].first ?? settings.words.last else { return }
        DispatchQueue.main.async { focus = .heard(next.id) }
    }
}
