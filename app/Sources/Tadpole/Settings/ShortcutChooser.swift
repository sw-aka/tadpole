import Combine
import TadpoleCore

/// What the chooser needs of `DictationKey`.
@MainActor
protocol KeyRemap: AnyObject {
    var state: DictationKey.State { get }
    func refresh() async
    func turnOn() async
    func turnOff() async
}

extension DictationKey: KeyRemap {}

/// Keeps the shortcut and the meaning of the Dictation key together. All changes of the shortcut go through here:
/// a key that sends F13 while nobody listens for F13 would do nothing at all.
@MainActor
final class ShortcutChooser: ObservableObject {
    enum Choice { case simple, dictationKey }

    static let simple = HotKey.standard

    @Published private(set) var isWorking = false
    /// Why the last choice did not take effect.
    @Published private(set) var problem: String?

    private let settings: AppSettings
    private let key: KeyRemap

    init(settings: AppSettings, key: KeyRemap) {
        self.settings = settings
        self.key = key
    }

    /// The shortcut in words. While the Dictation key sends F13, nobody sees a key with that name.
    static func spoken(_ hotKey: HotKey, _ state: DictationKey.State) -> String {
        choice(hotKey, state) == .dictationKey ? "the Dictation key" : KeyNames.spoken(hotKey)
    }

    /// `nil` for any other shortcut.
    static func choice(_ hotKey: HotKey, _ state: DictationKey.State) -> Choice? {
        if hotKey == simple { return .simple }
        return hotKey == .f13 && [.on, .onByOthers].contains(state) ? .dictationKey : nil
    }

    /// The state is unknown until it was read, and it can change outside of the app.
    func refresh() async {
        guard !isWorking else { return }
        await key.refresh()
        // Left over, for example because macOS refused to change it back.
        guard !isWorking, settings.hotKey != .f13, key.state == .on else { return }
        isWorking = true
        await key.turnOff()
        isWorking = false
    }

    func choose(_ choice: Choice) async {
        guard choice == .dictationKey else { return await use(Self.simple) }
        await work {
            if ![.on, .onByOthers].contains(key.state) { await key.turnOn() }
            switch key.state {
            case .on, .onByOthers:
                if settings.hotKey != .f13 { settings.earlierHotKey = settings.hotKey }
                settings.hotKey = .f13
            // The view explains these two from the state.
            case .taken, .failed: break
            case .off: problem = "The Dictation key could not be changed."
            }
        }
    }

    /// Back to the shortcut from before.
    func leaveDictationKey() async { await use(settings.earlierHotKey) }

    private var wanted: HotKey?

    func use(_ hotKey: HotKey) async {
        // The last choice counts, also while the one before is still at work.
        wanted = hotKey
        while isWorking, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
        guard wanted == hotKey else { return }
        await work {
            settings.hotKey = hotKey
            guard hotKey != .f13 else { return }
            switch key.state {
            case .on, .failed: await key.turnOff()
            case .off, .onByOthers, .taken: break
            }
        }
    }

    private func work(_ body: () async -> Void) async {
        guard !isWorking else { return }
        isWorking = true
        problem = nil
        await body()
        isWorking = false
    }

    /// What choosing the Dictation key does, or why it is not possible.
    static func explanation(_ state: DictationKey.State) -> String {
        let press = "Press the microphone key (F5 on most MacBooks) to start and stop."
        switch state {
        case .off, .on, .failed: return "\(press) Tadpole makes that key send F13 and listens for F13. The key no longer starts Apple's Dictation."
        case .onByOthers: return "\(press) On this Mac it already sends F13. Tadpole just uses that and changes nothing."
        case .taken: return "Not available. Something else on this Mac already gives the microphone key another job, and Tadpole leaves that alone."
        }
    }
}
