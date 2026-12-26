import AppKit
import AVFoundation
import Combine
import ServiceManagement
import TadpoleCore

/// Everything the windows and the menu share.
@MainActor
final class AppModel: ObservableObject {
    enum Page: Hashable {
        case history, transcription, settings, setup
        var title: String {
            switch self {
            case .history: return "History"
            case .transcription: return "Transcription"
            case .settings: return "Settings"
            case .setup: return "Setup"
            }
        }
    }

    let paths: Paths
    let store: HistoryStore
    let settings: AppSettings
    let connection: any Connection
    let center: DictationCenter
    let hotKeys: HotKeys
    let engines: Engines
    let shortcut: ShortcutChooser
    let dictationKey: DictationKey
    let updates: Updates
    let guided: GuidedSetup
    let codeEntry: CodeEntry
    let clipboard: SystemClipboard
    let permissions: Permissions
    let loginItem = LoginItem()
    let history: HistoryModel
    let player: AudioPlayer
    @Published var page: Page = .history { didSet { if page != oldValue { leaveNumbers() } } }
    let copySeconds: NumberEditor
    let textDays: NumberEditor
    let audioHours: NumberEditor
    /// Of the model on this Mac.
    let unloadMinutes: NumberEditor

    /// Prepared ahead, so the next recording starts without delay.
    private let spare: SpareMicrophone
    private let paster: Paster
    private let sounds = Sounds()
    private var bag = Set<AnyCancellable>()
    /// Tests do not wait for it.
    private(set) var purgeTimer: Timer?

    /// Needs the instance lock. `defaults` are the ones of `settings`. `connection` replaces the one of `engines`, for the
    /// developer mode. Tests and pictures bring their own parts.
    init(paths: Paths, settings: AppSettings, defaults: UserDefaults, engines: Engines, connection: (any Connection)? = nil, testAudio: URL?,
         clipboard: SystemClipboard? = nil, permissions: Permissions? = nil, dictationKey: DictationKey? = nil, updates: Updates? = nil,
         codeEntry: CodeEntry? = nil) throws {
        self.paths = paths
        self.settings = settings
        paths.emptyCopies()
        player = AudioPlayer(copies: paths.copies)
        self.clipboard = clipboard ?? .shared
        // A file in place of the microphone needs no permission, so the developer mode asks for none.
        self.permissions = permissions ?? (testAudio == nil ? Permissions(clipboard: clipboard) : Permissions(preview: .granted, accessibility: .granted, clipboard: .granted))
        self.engines = engines
        self.codeEntry = codeEntry ?? CodeEntry { try await engines.connect(code: $0) }
        // The developer mode has its own settings, and must not change the key for the real app.
        let dictationKey = dictationKey ?? (testAudio == nil ? DictationKey() : DictationKey(preview: .off))
        self.dictationKey = dictationKey
        shortcut = ShortcutChooser(settings: settings, key: dictationKey)
        self.updates = updates ?? Updates()
        guided = GuidedSetup(defaults: defaults)
        paster = Paster(clipboard: clipboard)
        hotKeys = HotKeys(isActive: testAudio == nil)
        store = try HistoryStore(paths: paths)
        self.connection = connection ?? engines
        copySeconds = NumberEditor(settings.copySeconds, range: AppSettings.copySeconds) { settings.copySeconds = $0; return $0 }
        textDays = NumberEditor(settings.retention.textDays, range: AppSettings.textDays) { settings.retention.textDays = $0; return $0 }
        audioHours = NumberEditor(settings.retention.audioHours, range: AppSettings.audioHours) { settings.retention.audioHours = $0; return $0 }
        unloadMinutes = NumberEditor(engines.unloadMinutes, range: 0...1440) { try await engines.setUnloadMinutes($0); return engines.unloadMinutes }
        history = HistoryModel(store: store)
        spare = SpareMicrophone(settings: settings, testAudio: testAudio)
        let (spare, paster, sounds) = (spare, paster, sounds)
        var environment = DictationCenter.Environment(
            makeInput: { spare.take() }, connection: self.connection,
            focus: { await Focus.snapshot() },
            deliver: { await paster.deliver($0, $1, onTaken: $2) },
            play: { if settings.sounds { sounds.play($0) } })
        // VoiceOver first reads the message, and then has to find the button.
        environment.copyTime = { max(TimeInterval(settings.copySeconds), NSWorkspace.shared.isVoiceOverEnabled ? 20 : 0) }
        environment.words = { settings.wordList }
        environment.copy = { (clipboard ?? .shared).write($0) }
        center = DictationCenter(paths: paths, store: store, environment: environment)
        center.recover { settings.retention }
        usesTestAudio = testAudio != nil

        center.$isRecording.sink { [hotKeys] in hotKeys.setEscape($0) }.store(in: &bag)
        center.$isRecording.removeDuplicates().dropFirst().sink { $0 ? Focus.wake() : Focus.rest() }.store(in: &bag)
        hotKeys.name = { [dictationKey = self.dictationKey] in ShortcutChooser.spoken($0, dictationKey.state) }
        settings.$hotKey.sink { [hotKeys] in hotKeys.use($0) }.store(in: &bag)
        NSWorkspace.shared.publisher(for: \.isVoiceOverEnabled).dropFirst().receive(on: RunLoop.main).sink { [hotKeys] _ in hotKeys.checkSystem() }.store(in: &bag)
        settings.$microphone.dropFirst().receive(on: RunLoop.main).sink { _ in spare.renew() }.store(in: &bag)
        engines.$unloadMinutes.dropFirst().sink { [unloadMinutes] in unloadMinutes.show($0) }.store(in: &bag)
        self.permissions.$microphone.sink { state in if state == .granted { spare.isAllowed = true } }.store(in: &bag)
        // VoiceOver does not notice what changes elsewhere on the page.
        engines.models.$state.removeDuplicates().dropFirst().sink { [weak self] state in
            switch state {
            case .ready: self?.announce("The speech model is ready")
            case .failed(let message, _): self?.announce(message)
            default: break
            }
        }.store(in: &bag)
        self.codeEntry.$problem.compactMap { $0 }.sink { [weak self] in self?.announce($0) }.store(in: &bag)
        engines.$serverState.removeDuplicates().dropFirst().sink { [weak self] state in
            guard let self, [.transcription, .setup].contains(page) else { return }
            switch state {
            case .connected: announce("Connected")
            case .failed(let failure): announce(failure.message)
            case .unknown, .checking: break
            }
        }.store(in: &bag)
        center.$retranscribing.map { Set($0.keys) }.removeDuplicates().scan((Set<UUID>(), Set<UUID>())) { ($0.1, $1) }
            .sink { [weak self] change in change.0.subtracting(change.1).forEach { self?.announceResult($0) } }.store(in: &bag)
        player.$failed.compactMap { $0 }.sink { [weak self] _ in self?.announce(AudioPlayer.problem) }.store(in: &bag)
        guided.$step.removeDuplicates().dropFirst().sink { [weak self] in self?.announce($0.spoken) }.store(in: &bag)
        // Shown next to the choice, so somebody who just chose a shortcut would not hear that it does not work.
        for warning in [hotKeys.$problem, hotKeys.$clash] {
            warning.removeDuplicates().dropFirst().compactMap { $0 }.sink { [weak self] in self?.announce($0) }.store(in: &bag)
        }
        hotKeys.onDictate = { [weak self] in
            self?.toggle()
            return self?.center.isRecording == true
        }
        hotKeys.allowsHold = { settings.holdToTalk }
        hotKeys.onLetGo = { [weak self] in self?.center.stop() }
        hotKeys.onEscape = { [weak self] in self?.center.cancel() }

        purgeTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.purge() }
        }
        // Timers stand still during sleep.
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                self?.purge()
                // A keyboard that was connected later does not have the mapping yet.
                if let key = self?.dictationKey, key.state == .on { Task { await key.refresh() } }
            }.store(in: &bag)
        self.updates.allowRecording = { [center] in center.acceptsRecordings = $0 }
        self.updates.isServingOthers = { [engines] in await engines.isServingOthers() }
        self.updates.isBusy = { [center] in center.isRecording || center.isProcessing || !center.retranscribing.isEmpty }
    }

    /// Tells VoiceOver. Tests listen here.
    lazy var announce: @MainActor (String) -> Void = { [center] text in
        if Self.mayAnnounce(isActive: NSApp?.isActive == true, isRecording: center.isRecording) { AccessibilityNotification.Announcement(text).post() }
    }

    /// Not while the user is in another app, and not while the microphone is on, because it would hear that.
    static func mayAnnounce(isActive: Bool, isRecording: Bool) -> Bool { isActive && !isRecording }

    /// Says what became of it, because the list just changes.
    func delete(_ id: UUID) {
        if player.playing == id { player.stop() }
        if history.delete(id) { announce("Deleted") } else if let problem = history.deleteProblem { announce(problem) }
    }

    /// The box says nothing about a recording that is transcribed again.
    private func announceResult(_ id: UUID) {
        guard let entry = try? store.entry(id), !entry.status.isActive else { return }
        announce(entry.problem ?? "Transcribed")
    }

    private let usesTestAudio: Bool

    private var numbers: [NumberEditor] { [copySeconds, textDays, audioHours, unloadMinutes] }

    /// A field that is still being edited does not notice that its page or window goes away.
    func leaveNumbers() { numbers.forEach { $0.leave() } }

    func windowOpens() { permissions.isWindowOpen = true }

    func windowCloses() {
        permissions.isWindowOpen = false
        player.stop()
        leaveNumbers()
        codeEntry.forget()
    }

    /// Saves everything typed in Settings, before the app quits.
    func saveFields() async {
        for number in numbers { await number.flush() }
    }

    /// Everything that has to be done before the app ends. The order counts: settings can need the speech helper, and a recording that is
    /// cut off or cancelled must not be blamed on a helper that has already ended. Returns texts that could not be saved.
    func quit() async -> [String] {
        await updates.quit()
        await saveFields()
        let unsaved = await center.prepareToQuit()
        await engines.stop(continuesDownload: updates.isInstalled)
        return unsaved
    }

    func purge() { center.purge(settings.retention) }

    /// What the dictation key does. The usual case goes straight to the recorder.
    func toggle() {
        guard !center.isRecording, !usesTestAudio else { return center.toggle() }
        if permissions.microphone != .granted { permissions.refresh() }
        switch permissions.microphone {
        case .granted: center.start()
        case .notAsked:
            // The answer can come much later, so it must not start a recording by itself.
            Task {
                guard await permissions.requestMicrophone() else { return }
                center.announce(BoxMessage(title: "Microphone allowed", ["Press the shortcut again to dictate."]))
            }
        case .missing: center.announce(BoxMessage(title: "Microphone access is off", ["Allow it in System Settings > Privacy & Security > Microphone."], isProblem: true))
        }
    }

    /// Something that dictation cannot do without is missing, and only the user can change that.
    var needsSetup: Bool { !guided.hasFinished || !permissions.hasEssentials || !speechIsOnItsWay }

    /// Also counts a download that goes on, and the clipboard, which only makes pasting nicer. The Setup page is there as long as this is true.
    var hasOpenSteps: Bool { needsSetup || engines.speech != .ready || permissions.clipboard != .granted }

    var usesDictationKey: Bool { ShortcutChooser.choice(settings.hotKey, dictationKey.state) == .dictationKey }
    /// The shortcut in a sentence.
    var spokenShortcut: String { ShortcutChooser.spoken(settings.hotKey, dictationKey.state) }

    /// Nothing is left for the user to do. A download that stopped needs the user.
    var speechIsOnItsWay: Bool { [.onItsWay, .ready].contains(engines.speech) }

    /// The step has what it is for. It can be skipped without.
    func hasDone(_ step: GuidedSetup.Step) -> Bool {
        switch step {
        case .speech: return engines.speech != .missing
        case .permissions: return permissions.hasEssentials
        case .shortcut: return hotKeys.problem == nil
        case .tryIt: return true
        }
    }

    var canSearch: Bool { guided.hasFinished && history.isLoaded && !history.hasNothing }

    func finishSetup() {
        guided.finish()
        page = .history
    }
}

@MainActor
final class SpareMicrophone {
    private let settings: AppSettings
    private let testAudio: URL?
    private var next: Microphone?
    var isAllowed = false { didSet { if isAllowed != oldValue { renew() } } }

    init(settings: AppSettings, testAudio: URL?) { self.settings = settings; self.testAudio = testAudio }

    func take() -> AudioInput {
        if let testAudio, let input = try? WAVInput(url: testAudio) { return input }
        let microphone = next ?? Microphone(settings.microphone)
        next = nil
        Task {
            // After this recording has its microphone running.
            try? await Task.sleep(for: .seconds(1))
            if next == nil { renew() }
        }
        return microphone
    }

    func renew() {
        guard isAllowed, testAudio == nil else { return }
        next = Microphone(settings.microphone)
        next?.prepare()
    }
}

/// Short sounds, played away from the main thread: starting a sound can wait for the audio system, and an
/// output device that is also a microphone makes it wait for the microphone permission.
final class Sounds: Sendable {
    private final class Player: @unchecked Sendable {
        private var players: [DictationSound: AVAudioPlayer] = [:]
        func play(_ sound: DictationSound) {
            let name = switch sound { case .start: "Tink"; case .stop: "Pop"; case .problem: "Basso" }
            guard let player = players[sound] ?? (try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: "/System/Library/Sounds/\(name).aiff"))) else { return }
            players[sound] = player
            player.stop()
            player.currentTime = 0
            player.volume = 0.35
            player.play()
        }
        func stop(_ sound: DictationSound) { players[sound]?.stop() }
    }

    private let queue = DispatchQueue(label: "tadpole.sounds", qos: .userInitiated)
    private let player = Player()

    func play(_ sound: DictationSound) {
        let asked = uptime()
        // After a wait, a late sound would only confuse.
        queue.async { [player] in
            guard uptime() - asked < 0.5 else { return }
            player.play(sound)
            // Starting it can be what waited.
            if uptime() - asked > 0.5 { player.stop(sound) }
        }
    }
}

/// Launch at login. The system's status counts, because the user can change it in System Settings.
@MainActor
final class LoginItem: ObservableObject {
    @Published private(set) var status = SMAppService.mainApp.status
    @Published private(set) var problem: String?

    func refresh() { status = SMAppService.mainApp.status }

    func set(_ enabled: Bool) {
        problem = nil
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { problem = "Could not change this: \(error.localizedDescription)" }
        refresh()
    }
}
