import AppKit
import Combine
import TadpoleCore

/// Finds, checks and installs new releases.
@MainActor
final class Updates: ObservableObject {
    enum State: Equatable {
        /// Built without a release repository, or not signed with a certificate of its own.
        case unavailable
        case idle(lastChecked: Date?)
        case checking
        case available(version: String, notes: String)
        case downloading(version: String, progress: Double)
        case installing(version: String)
        case failed(String)
    }

    /// Everything outside. Tests replace it.
    struct Environment {
        var defaults = UserDefaults.standard
        var now: () -> Date = { Date() }
        var app = Bundle.main.bundleURL
        var version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0-dev"
        /// Nil without updates.
        var client = (Bundle.main.object(forInfoDictionaryKey: "TadpoleReleaseRepository") as? String)
            .flatMap(ReleaseRepository.init).map { UpdateClient(repository: $0) }
        /// Opens the new app and deletes the folder with the old one once this process has ended.
        var reopen: (_ app: URL, _ folder: URL) throws -> Void = { try UpdateInstaller.reopen($0, deleting: $1) }
        /// From the run loop and not from a task: quitting waits for tasks, and none can run while another one is still on the way.
        var quit: @MainActor () -> Void = { RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } } }
        /// macOS does not quit an app while a dialog is open.
        var hasDialog: @MainActor () -> Bool = { NSApplication.shared.modalWindow != nil || NSApplication.shared.windows.contains { $0.attachedSheet != nil } }
        /// How long quitting may take to begin.
        var quitTime = Duration.seconds(5)
        var sizeLimit = 1_000_000_000
        var trialTime: TimeInterval = 30
        var busyPause = Duration.milliseconds(500)
    }

    @Published private(set) var state = State.unavailable
    @Published var checksDaily = true {
        didSet {
            environment.defaults.set(checksDaily, forKey: "updateChecksDaily")
            checkIfDue()
        }
    }
    /// The page of the newest release that is known. A link for everyone who has to install by hand.
    @Published private(set) var releasePage: URL?
    /// The update is ready and starts when nothing is recorded or transcribed any more.
    @Published private(set) var isWaiting = false
    /// The new app while it waits, for the tests.
    private(set) var waitingApp: URL?
    var version: String { environment.version }
    /// Whether something is being recorded or transcribed. An update never interrupts that, so without an answer it waits.
    var isBusy: () -> Bool = { true }
    /// Whether another device dictates through this Mac. It takes a moment to find out.
    var isServingOthers: () async -> Bool = { false }
    /// The new app is in place, and this one only has to quit.
    private(set) var isInstalled = false
    /// Called with false right before the app is replaced, and with true if it goes on after all.
    var allowRecording: (Bool) -> Void = { _ in }

    private let environment: Environment
    private let installer: UpdateInstaller?
    /// The newest release, when it is newer than this app.
    private var found: ReleaseVersion?
    private var lastChecked: Date?
    /// Counts the checks. One that is no longer the last one has nothing to say.
    private var looks = 0
    private var schedule: Task<Void, Never>?
    private var installation: Task<Void, Never>?
    /// Set before anything else happens when the app begins to quit.
    var isQuitting = false

    convenience init() { self.init(Environment()) }

    init(_ environment: Environment) {
        self.environment = environment
        // Without a number there is no newer, and without a certificate nothing to compare with.
        if environment.client != nil, let running = ReleaseVersion(environment.version), let certificate = UpdateInstaller.leafCertificate(of: environment.app) {
            installer = UpdateInstaller(app: environment.app.standardizedFileURL, running: running, certificate: certificate, sizeLimit: environment.sizeLimit, trialTime: environment.trialTime)
        } else {
            installer = nil
        }
        // Not through the property, whose observer would already start a check.
        _checksDaily = Published(initialValue: environment.defaults.object(forKey: "updateChecksDaily") as? Bool ?? true)
        lastChecked = environment.defaults.object(forKey: "updateLastChecked") as? Date
        if installer != nil { state = .idle(lastChecked: lastChecked) }
    }

    init(preview state: State) {
        environment = Environment(defaults: UserDefaults(suiteName: "com.alldeploy.tadpole.preview")!, client: nil)
        installer = nil
        self.state = state
    }

    deinit { schedule?.cancel() }

    /// Starts the daily checks.
    func start() {
        guard installer != nil, schedule == nil else { return }
        schedule = Task { [weak self] in
            // The start of the app comes first.
            try? await Task.sleep(for: .seconds(15))
            while !Task.isCancelled {
                self?.checkIfDue()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    func check() {
        guard !isWorking else { return }
        state = .checking
        look(quietly: false)
    }

    /// A failure is not shown. The next try is an hour later.
    func checkIfDue() {
        guard checksDaily, !isWorking else { return }
        if let lastChecked, (0..<86_400).contains(environment.now().timeIntervalSince(lastChecked)) { return }
        look(quietly: true)
    }

    func skip(_ version: String) {
        guard case .available(version, _) = state else { return }
        environment.defaults.set(version, forKey: "updateSkippedVersion")
        found = nil
        state = .idle(lastChecked: lastChecked)
    }

    /// Downloads, checks, replaces the app and opens it again.
    func install() {
        guard let installer, let client = environment.client, let found, !isWorking, !isQuitting else { return }
        looks += 1
        if let obstacle = installer.obstacle { return state = .failed(obstacle) }
        state = .downloading(version: found.description, progress: 0)
        let report: @Sendable (Double) -> Void = { [weak self] progress in Task { @MainActor in self?.show(progress) } }
        installation = Task {
            var folder: URL?
            do {
                let place = try installer.makeFolder()
                folder = place
                let archive = place.appendingPathComponent("update.zip")
                try await client.download(found, to: archive, progress: report)
                state = .installing(version: found.description)
                let preparation = Task.detached { try installer.prepare(archive, version: found, in: place) }
                let new = try await withTaskCancellationHandler { try await preparation.value } onCancel: { preparation.cancel() }
                var hasWaited: Bool
                repeat {
                    hasWaited = false
                    while await mustWait() {
                        waitingApp = new
                        isWaiting = true
                        hasWaited = true
                        try await Task.sleep(for: environment.busyPause)
                    }
                    // An open dialog can take days, and macOS deletes temporary files after three.
                    if hasWaited {
                        do { try await Task.detached { try installer.check(new, version: found) }.value } catch {
                            throw UpdateProblem("The update was damaged while it waited. Try again.")
                        }
                    }
                } while hasWaited
                isWaiting = false
                // The user may have quit, which must not open the app again.
                try Task.checkCancellation()
                if isQuitting { throw CancellationError() }
                // No pause from here to the swap, so nothing can be recorded meanwhile or before the app quits.
                allowRecording(false)
                try installer.swap(new) { try environment.reopen(installer.app, place) }
                isInstalled = true
            } catch {
                if !isQuitting { allowRecording(true) }
                if let folder { try? FileManager.default.removeItem(at: folder) }
                isWaiting = false
                state = .failed(error.localizedDescription)
                return
            }
            environment.quit()
            try? await Task.sleep(for: environment.quitTime)
            guard !isQuitting else { return }
            allowRecording(true)
            state = .failed("The update is installed. Quit Tadpole and open it again to use it.")
        }
    }

    /// The own dictation is looked at last, because it can begin while the others are asked.
    private func mustWait() async -> Bool {
        if isBusy() || environment.hasDialog() { return true }
        let isServing = await isServingOthers()
        return isServing || isBusy() || environment.hasDialog()
    }

    /// Called when the app begins to quit. An update that is not in place yet is given up, and its files are deleted.
    func quit() async {
        isQuitting = true
        schedule?.cancel()
        installation?.cancel()
        await installation?.value
    }

    private var isWorking: Bool {
        guard installer != nil else { return true }
        switch state {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    private func look(quietly: Bool) {
        guard let client = environment.client, let installer else { return }
        looks += 1
        let look = looks
        Task {
            do {
                let newest = try await client.latest()
                // The user started something else meanwhile.
                guard look == looks else { return }
                lastChecked = environment.now()
                environment.defaults.set(lastChecked, forKey: "updateLastChecked")
                releasePage = client.repository.page(newest)
                if case .available(newest.description, _) = state { return }
                let isSkipped = quietly && environment.defaults.string(forKey: "updateSkippedVersion") == newest.description
                guard newest > installer.running, !isSkipped else {
                    found = nil
                    return state = .idle(lastChecked: lastChecked)
                }
                found = newest
                state = .available(version: newest.description, notes: "")
                let notes = await client.notes(newest)
                if case .available(newest.description, _) = state { state = .available(version: newest.description, notes: notes) }
            } catch {
                if !quietly, look == looks { state = .failed(error.localizedDescription) }
            }
        }
    }

    private func show(_ progress: Double) {
        guard case .downloading(let version, let shown) = state, progress - shown >= 0.01 else { return }
        state = .downloading(version: version, progress: progress)
    }
}
