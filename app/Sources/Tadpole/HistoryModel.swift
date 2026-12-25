import AVFAudio
import Combine
import Foundation
import TadpoleCore

@MainActor
final class HistoryModel: ObservableObject {
    @Published private(set) var entries: [HistoryEntry] = []
    /// What `entries` was searched for. While the next search runs, it is not `search`.
    @Published private(set) var searched = ""
    @Published private(set) var isLoaded = false
    @Published private(set) var problem: String?
    /// An old history is still there that could not be read.
    @Published private(set) var damage: String?
    /// Stays until the next attempt or until another recording is selected. Reading the list again does not clear it.
    @Published private(set) var deleteProblem: String?
    @Published var search = "" { didSet { if search != oldValue { reload() } } }
    @Published var selection: UUID? { didSet { if selection != oldValue { deleteProblem = nil } } }

    /// Command-F. The search field takes it back.
    @Published var wantsSearch = false

    /// There is no recording at all, not just none that was searched for.
    var hasNothing: Bool { isLoaded && entries.isEmpty && search.isEmpty && searched.isEmpty && problem == nil && damage == nil && deleteProblem == nil }

    var selected: HistoryEntry? { entries.first { $0.id == selection } }

    private let store: HistoryStore
    private var isLoading = false
    private var needsReload = false
    private var retrying: Task<Void, Never>?

    init(store: HistoryStore) {
        self.store = store
        store.onChange = { [weak self] in Task { @MainActor in self?.reload() } }
        reload()
    }

    /// Reads away from the main thread. Several changes at once lead to one more read, not many.
    func reload() {
        guard !isLoading else { needsReload = true; return }
        isLoading = true
        let store = store, search = search
        Task {
            let result = await Task.detached { Result { (try store.entries(search: search), store.notice) } }.value
            switch result {
            case .success(let (found, notice)):
                if searched != search { searched = search }
                if entries != found { entries = found }
                problem = nil
                if damage != notice { damage = notice }
            case .failure(let error):
                let message = Failure(error).message
                if problem != message { problem = message }
                retry()
            }
            isLoaded = true
            isLoading = false
            if needsReload { needsReload = false; reload() }
        }
    }

    /// A backup program can lock history for a moment. Without another change, the error would stay on the page.
    private func retry() {
        guard retrying == nil else { return }
        retrying = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            self?.retrying = nil
            self?.reload()
        }
    }

    /// Whether it is gone. If not, `deleteProblem` can say why.
    @discardableResult
    func delete(_ id: UUID) -> Bool {
        let index = entries.firstIndex { $0.id == id }
        deleteProblem = nil
        do {
            guard try store.delete(id) else { return false }
            if selection == id, let index {
                let rest = entries.filter { $0.id != id }
                selection = rest.isEmpty ? nil : rest[min(index, rest.count - 1)].id
            }
            return true
        } catch {
            deleteProblem = Failure(error).message
            return false
        }
    }

    func deleteDamaged() {
        deleteProblem = nil
        do { try store.deleteDamaged() } catch { deleteProblem = Failure(error).message }
    }

    func audioURL(_ id: UUID) -> URL { store.audioURL(id) }
}

@MainActor
final class AudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playing: UUID?
    @Published private(set) var position: Double = 0
    /// The recording that could not be played. Until the next attempt.
    @Published private(set) var failed: UUID?
    static let problem = "The recording cannot be played. Its file is damaged or no longer there."
    private var player: AVAudioPlayer?
    private var timer: Timer?

    private let copies: URL

    init(copies: URL) { self.copies = copies }

    func open(_ url: URL) -> AVAudioPlayer? {
        let copy = try? RecordingFile.correctedCopy(url, in: copies)
        // The player keeps the file open, so the copy can go at once.
        defer { if let copy { try? FileManager.default.removeItem(at: copy) } }
        guard let player = try? AVAudioPlayer(contentsOf: copy ?? url), player.duration > 0 else { return nil }
        return player
    }

    func toggle(_ id: UUID, _ url: URL) {
        failed = nil
        if playing == id { return stop() }
        stop()
        guard let player = open(url) else { return failed = id }
        player.delegate = self
        guard player.play() else { return failed = id }
        self.player = player
        playing = id
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self, let player = self.player { self.position = player.currentTime / player.duration } }
        }
    }

    func stop() {
        player?.stop()
        player = nil
        timer?.invalidate()
        timer = nil
        playing = nil
        position = 0
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in if self.player === player { self.stop() } }
    }
}
