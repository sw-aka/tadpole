import SwiftUI
import TadpoleCore

struct ShortcutStep: View {
    @ObservedObject private var settings: AppSettings
    @ObservedObject private var hotKeys: HotKeys
    @ObservedObject private var chooser: ShortcutChooser
    @ObservedObject private var key: DictationKey
    init(model: AppModel) { settings = model.settings; hotKeys = model.hotKeys; chooser = model.shortcut; key = model.dictationKey }

    var body: some View {
        let choice = ShortcutChooser.choice(settings.hotKey, key.state)
        VStack(spacing: 20) {
            StepHeading(title: "Choose your shortcut", text: "Press it once to start talking and again to stop.")
            HStack(spacing: 16) {
                ShortcutCard(title: "Control + Option + Space", text: "Works on every keyboard and leaves your keys as they are.",
                             isSelected: choice == .simple) { pick(.simple) } keys: {
                    KeyCap(symbol: "control", name: "control", width: 62)
                    KeyCap(symbol: "option", name: "option", width: 62)
                    KeyCap(name: "space", width: 100)
                }
                ShortcutCard(title: "Dictation key", text: ShortcutChooser.explanation(key.state),
                             isSelected: choice == .dictationKey) { pick(.dictationKey) } keys: {
                    KeyCap(symbol: "microphone", name: "F5", width: 62)
                }
                .disabled(key.state == .taken && choice != .dictationKey)
            }
            .fixedSize(horizontal: false, vertical: true)
            // Not `disabled`: the change is quick, and all of it would flicker.
            .allowsHitTesting(!chooser.isWorking)
            VStack(spacing: 8) {
                ForEach(problems, id: \.self) { Problem($0) }
                if choice == nil { Text("Right now it is \(ShortcutChooser.spoken(settings.hotKey, key.state)). Choosing one of these replaces it.") }
                Text("You can change this to any shortcut you want in Settings at any time.").foregroundStyle(.secondary)
            }
            .font(.callout)
        }
        .task { await chooser.refresh() }
    }

    private var problems: [String] {
        var failure: String?
        if case .failed(let message) = key.state { failure = message }
        return [failure, chooser.problem, hotKeys.problem, hotKeys.clash].compactMap { $0 }
    }

    private func pick(_ choice: ShortcutChooser.Choice) { Task { await chooser.choose(choice) } }
}

/// Large, because this is the one thing about Tadpole that the user has to remember.
private struct ShortcutCard<Keys: View>: View {
    let title: String
    let text: String
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder var keys: Keys
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 18) {
                HStack(spacing: 8) { keys }.frame(height: 62).padding(.top, 16).opacity(isEnabled ? 1 : 0.4)
                VStack(spacing: 6) {
                    Text(title).font(.title3.weight(.semibold)).foregroundStyle(isEnabled ? .primary : .secondary)
                    Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.center)
                Spacer(minLength: 0)
            }
            .padding(20).frame(maxWidth: .infinity, minHeight: 230, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle").font(.title2)
                    .symbolRenderingMode(isSelected ? .palette : .monochrome)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.tertiary), .tint).padding(12).opacity(isEnabled ? 1 : 0)
            }
            .card(isSelected: isSelected)
            .contentShape([.interaction, .focusEffect], RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(CardButtonStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(text)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, action)
    }
}

/// The plain style fades a disabled card, but its text says why it is disabled.
private struct CardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.opacity(configuration.isPressed ? 0.7 : 1) }
}

/// A key as it looks on a keyboard from Apple.
struct KeyCap: View {
    var symbol: String?
    let name: String
    var width: CGFloat = 54
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).font(.system(size: 17, weight: .medium)).frame(height: 20) }
            Text(name).font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(.primary.opacity(0.8))
        .frame(width: width, height: 56)
        .background {
            let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
            shape.fill(scheme == .dark ? Color(white: 0.26) : .white)
                .overlay { shape.strokeBorder(.primary.opacity(scheme == .dark ? 0.16 : 0.12)) }
                .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.18), radius: 1, y: 1.5)
        }
        .accessibilityHidden(true)
    }
}
