import Combine
import Foundation
import os

private let log = Logger(subsystem: "com.alldeploy.tadpole", category: "dictation")

public enum DictationSound: Sendable { case start, stop, problem }

/// Runs dictations: recording, live text, result, history and delivery. Independent of any window.
@MainActor
public final class DictationCenter: ObservableObject {
    public struct Environment {
        public var makeInput: @MainActor () -> AudioInput
        public var connection: any Connection
        /// Where the keyboard focus is. Called when the user stops talking.
        public var focus: @MainActor () async -> FocusSnapshot?
        /// Gets the text and the focus from back then, and calls the last one as soon as another app has the text.
        public var deliver: @MainActor (String, FocusSnapshot?, @escaping @MainActor () -> Void) async -> Delivery
        public var play: @MainActor (DictationSound) -> Void
        /// The names and brands to correct, as they are now.
        public var words: @MainActor () -> WordList = { WordList() }
        public var transcription = Transcription()
        /// Recording goes on for a moment after the stop key, because the last word is still on its way
        /// through the audio hardware.
        public var tail: TimeInterval = 0.25
        /// The start sound says that the microphone works. A slow one, as in some headsets, does not keep it longer than this.
        public var startSoundDelay: TimeInterval = 0.8
        /// The box says "Transcribing" from the stop on, and the time left when it takes longer than this.
        public var timeLeftDelay: TimeInterval = 2
        /// How long the box waits for the other app to take the text, before it leaves without "Pasted".
        public var takenDelay: TimeInterval = 3
        /// The check mark, including the time it takes to bend.
        public var pastedTime: TimeInterval = 0.95
        /// How long the box offers a text that was not pasted, and what its button does.
        public var copyTime: @MainActor () -> TimeInterval = { 4 }
        public var copy: @MainActor (String) -> Void = { _ in }
        /// Quitting waits for a paste, and says so if that takes longer than this.
        public var quitNoteDelay: TimeInterval = 1
        /// How long a message about an earlier dictation stays in the box of the next one.
        public var noteTime: TimeInterval = 4
        /// How long the connection has to be gone, or the model to load, before the box says so. Short drops pass unnoticed.
        public var troubleDelay: TimeInterval = 3
        /// Waits between attempts to write to history after a failure; the last one repeats.
        public var historyRetry: [TimeInterval] = [1, 3, 10, 30, 60]
        public var makeRecorder: @MainActor (URL, AudioInput, @escaping @Sendable (Recorder.Update) -> Void) -> Recorder = {
            Recorder(url: $0, input: $1, onUpdate: $2)
        }

        public init(makeInput: @escaping @MainActor () -> AudioInput, connection: any Connection,
                    focus: @escaping @MainActor () async -> FocusSnapshot? = { nil },
                    deliver: @escaping @MainActor (String, FocusSnapshot?, @escaping @MainActor () -> Void) async -> Delivery,
                    play: @escaping @MainActor (DictationSound) -> Void = { _ in }) {
            self.makeInput = makeInput
            self.connection = connection
            self.focus = focus
            self.deliver = deliver
            self.play = play
        }
    }

    /// One dictation from key press to result.
    private final class Job {
        let id = UUID()
        let created = Date()
        var ended: Date?
        /// `uptime` when the user stopped.
        var stopped: TimeInterval?
        var focus: Task<FocusSnapshot?, Never>?
        var recorder: Recorder!
        var live: LiveSession?
        /// Where it goes at the moment.
        var client: ServerClient?
        /// The chosen server was away, so this Mac does the work.
        var usesThisMac = false
        /// How far the words in the box go, in samples. After a change of the server they wait until it is there too.
        var shownUpTo = 0
        /// How far the one that works on it is, in samples.
        var processed = 0
        var work: Task<Void, Never>?
        var activity: NSObjectProtocol?
        var cancelled = false
        /// The file is complete and history knows it.
        var closed = false
        /// The user closed the box while it was processing: the text goes to history only.
        var dismissed = false
        /// Why the recording ended early.
        var fileProblem: String?
        /// The text has arrived.
        var isDelivering = false
        var hasStartSound = false
        var microphoneNotice: AudioNotice?
        /// About the server, other than a missing connection.
        var connectionNote: String?
        /// What is wrong with the connection, and since when (`uptime`).
        var trouble: Failure?
        var troubleSince: TimeInterval?
        var connectedAt: TimeInterval?
        /// Since when the server loads its model.
        var loadingSince: TimeInterval?

        var details: HistoryStore.Details {
            .init(created: created, samples: recorder.total ?? 0, ended: ended, remark: fileProblem)
        }
    }

    private typealias Write = @Sendable (HistoryStore) throws -> Void

    @Published public private(set) var isRecording = false
    @Published public private(set) var isProcessing = false
    @Published public private(set) var lastText: String?
    @Published public private(set) var problem: String?
    /// Progress of recordings that are being transcribed again.
    @Published public private(set) var retranscribing: [UUID: ProgressEstimator] = [:]
    public let box = BoxModel()
    /// For tests and the developer mode.
    public var onFinished: ((UUID, Result<String, Failure>, Delivery?) -> Void)?

    /// False when the app is about to quit, which would cut a new recording off.
    public var acceptsRecordings = true

    private let paths: Paths
    private let store: HistoryStore
    private let environment: Environment
    private let storeQueue = DispatchQueue(label: "tadpole.history", qos: .userInitiated)
    private var current: Job?
    private var jobs: [Job] = []
    private var shown: Job?
    private var lastDelivery: Task<Void, Never>?
    private var isQuitting = false
    private var messageCount = 0
    private var messageShown: TimeInterval = 0
    /// A message about an earlier dictation, shown in the box of the current one for a moment.
    private var passing: (message: BoxMessage, until: TimeInterval)?
    /// The same, when the current one ended too soon to read it. Shown after its result.
    private var waiting: BoxMessage?
    /// Results that history has not taken yet.
    private var unsaved: [UUID: Write] = [:]
    /// The texts among them.
    private var unsavedTexts: [UUID: HistoryStore.Unsaved] = [:]
    private var retrying: Task<Void, Never>?
    private var retranscriptions: [UUID: Task<Void, Never>] = [:]
    private var historyProblem: String?

    public init(paths: Paths, store: HistoryStore, environment: Environment) {
        self.paths = paths
        self.store = store
        self.environment = environment
    }

    // MARK: Commands

    public func toggle() { isRecording ? stop() : start() }

    public func start() {
        guard current == nil, acceptsRecordings else { return }
        let job = Job()
        store.claim(job.id)
        // The microphone comes first. Nothing below may delay it.
        job.recorder = environment.makeRecorder(paths.recording(job.id), environment.makeInput()) { [weak self, weak job] update in
            Task { @MainActor in
                guard let self, let job else { return }
                self.handle(update, job)
            }
        }
        job.recorder.start()
        job.work = Task { await self.transcribe(job) }
        let id = job.id, created = job.created
        store { try $0.add(id, created: created) }
        job.activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Dictation")
        current = job
        jobs.append(job)
        shown = job
        isRecording = true
        // A message that has only just appeared moves into the new box.
        if case .message(let message) = box.mode, uptime() - messageShown < 2 {
            passing = (message, uptime() + environment.noteTime)
            refreshLater()
        } else if let waiting {
            passing = (waiting, uptime() + environment.noteTime)
            self.waiting = nil
            refreshLater()
        }
        messageCount += 1
        refreshNote(job)
        box.start()
        Task {
            try? await Task.sleep(for: .seconds(environment.startSoundDelay))
            playStart(job)
        }
        log.info("recording started \(id)")
    }

    public func stop() {
        guard let job = current else { return }
        end(job)
        job.stopped = uptime()
        job.focus = Task { await environment.focus() }
        isProcessing = true
        // A server that keeps up is a second or two behind.
        box.isFinishing = !box.words.isEmpty && job.processed > 0 && job.recorder.available - job.processed < 15 * sampleRate
        box.mode = .processing
        box.voice.settle()
        // Notes about the microphone end here, and the others change.
        refreshNote(job)
        environment.play(.stop)
        Task {
            try? await Task.sleep(for: .seconds(environment.timeLeftDelay))
            guard shown === job, box.mode == .processing, !job.isDelivering else { return }
            // The first number at once, if there is one.
            box.progress.tick(at: uptime())
            box.isLongWait = true
            await everySecond {
                guard self.shown === job, self.box.mode == .processing, !job.isDelivering else { return false }
                self.box.progress.tick(at: uptime())
                return true
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(environment.tail))
            let samples = await job.recorder.stop()
            job.ended = Date()
            let id = job.id, details = job.details
            store { try $0.setStatus(id, .transcribing, details) }
            job.closed = true
            log.info("recording ended \(id), \(samples) samples")
        }
    }

    /// While recording: stops and does not transcribe. The audio stays in history until it expires, so a
    /// wrong key press loses nothing. While processing: only hides the box.
    public func cancel() {
        guard let job = current else {
            // Once the text has arrived it is pasted, whatever the box does.
            if box.mode == .processing, let shown, !shown.isDelivering { shown.dismissed = true }
            shown = nil
            passing = nil
            if case .message = box.mode { return showWaiting() }
            waiting = nil
            box.mode = .hidden
            return
        }
        end(job)
        job.cancelled = true
        // Escape is about this recording, not about trouble with the one before.
        if passing?.message.isProblem == true { keepForLater() }
        passing = nil
        environment.play(.stop)
        show(.message(.cancelled(hasAudio: job.recorder.available > 0)), seconds: 2)
        Task {
            let samples = await job.recorder.stop()
            // A server that stopped reading does not take the message. Nothing here waits for it.
            Task {
                await job.live?.cancel()
                job.work?.cancel()
            }
            job.ended = Date()
            let id = job.id, details = job.details
            if samples == 0 {
                _ = await save(id) { try $0.discard(id) }
            } else if await !save(id, { try $0.setStatus(id, .cancelled, details) }) {
                tell(job, .cancelledUnsaved)
            }
            finish(job, .failure(.cancelled), nil)
        }
    }

    /// For the time left. Not after a pause of a second each, because those add up.
    private func everySecond(_ work: () -> Bool) async {
        var next = uptime()
        repeat {
            next = max(next + 1, uptime() + 0.5)
            try? await Task.sleep(for: .seconds(next - uptime()))
        } while !Task.isCancelled && work()
    }

    /// With the first audio, or when that takes too long. Not after the stop, which has its own sound.
    private func playStart(_ job: Job) {
        guard current === job, !job.hasStartSound else { return }
        job.hasStartSound = true
        environment.play(.start)
    }

    private func end(_ job: Job) {
        current = nil
        isRecording = false
    }

    /// Transcribes a recording from history again. The result only goes into history.
    public func retranscribe(_ id: UUID) {
        guard retranscribing[id] == nil else { return }
        retranscribing[id] = ProgressEstimator()
        let ticking = Task {
            await everySecond {
                self.retranscribing[id]?.tick(at: uptime())
                return self.retranscribing[id] != nil
            }
        }
        let file = paths.recording(id)
        store.claim(id)
        retranscriptions[id] = Task {
            defer {
                retranscriptions[id] = nil
                ticking.cancel()
            }
            let claimed = Claim()
            await storeAndWait { store in
                guard let entry = try store.entry(id), !entry.status.isActive else { return }
                let details = HistoryStore.Details(created: entry.created, samples: entry.samples)
                try store.setStatus(id, .transcribing, details)
                claimed.details = details
            }
            guard let details = claimed.details else { retranscribing[id] = nil; return }
            let result: Result<String, Failure>
            do {
                guard FileManager.default.fileExists(atPath: file.path) else { throw Failure.local("The audio has expired.") }
                let route = try await environment.connection.route()
                let text = try await environment.transcription.upload(file: file, copies: paths.copies, route: route, standIn: await standIn(for: route),
                                                                             deadline: uptime() + environment.transcription.retranscribeRetry) { event in
                    let time = uptime()
                    Task { @MainActor in
                        switch event {
                        case .uploadProgress(let processed, let total): self.retranscribing[id]?.update(processed: processed, total: total, at: time)
                        case .standIn: if self.retranscribing[id] != nil { self.retranscribing[id] = ProgressEstimator() }
                        case .live, .uploading, .waiting: break
                        }
                    }
                }
                result = .success(environment.words().apply(text))
            } catch {
                // Only quitting cancels it. The entry says the same as after a crash.
                result = .failure(Failure(error) == .cancelled ? .local(HistoryStore.interrupted) : Failure(error))
            }
            _ = await save(id, result, details)
            retranscribing[id] = nil
            onFinished?(id, result, nil)
        }
    }

    public func purge(_ retention: Retention) { store { try $0.purge(retention) } }

    /// Run once at start. Turns what the last run left behind into failed recordings and drops what has
    /// expired. If the disk is full or the database is locked, the app works anyway and this is tried again.
    public func recover(_ retention: @escaping @MainActor () -> Retention) {
        Task {
            var count = 0
            var shown: String?
            while true {
                let limits = retention()
                let recovery = await attempt { try $0.recover() }
                let purge = await attempt { try $0.purge(limits) }
                guard let failure = recovery ?? purge else { break }
                if shown == nil || problem == nil || problem == shown {
                    shown = "Earlier recordings could not be checked. \(failure) Trying again."
                    problem = shown
                }
                log.error("history recovery failed")
                try? await Task.sleep(for: .seconds(environment.historyRetry[min(count, environment.historyRetry.count - 1)]))
                count += 1
            }
            if shown != nil, problem == shown { problem = nil }
        }
    }

    /// Closes the file of a running recording before the app quits. It shows up as failed at the next start.
    /// Recordings that are being transcribed again are cancelled, and can be transcribed later.
    /// Returns the texts that could not be saved anywhere, oldest first.
    @discardableResult
    public func prepareToQuit() async -> [String] {
        if let job = current {
            end(job)
            _ = await job.recorder.stop()
        }
        // The old clipboard may still have to be put back. A text that comes from now on only goes into history.
        isQuitting = true
        let note = Task {
            try? await Task.sleep(for: .seconds(environment.quitNoteDelay))
            // An app that hangs can take 15 s. The app ends right after it.
            if !Task.isCancelled { show(.message(.quitting), seconds: 60) }
        }
        await lastDelivery?.value
        note.cancel()
        while let task = retranscriptions.values.first {
            task.cancel()
            await task.value
        }
        await storeAndWait { _ in }
        await writeUnsaved()
        let left = unsavedTexts.values.sorted { $0.details.created < $1.details.created }
        guard !left.isEmpty, await attempt({ try $0.putAside(left) }) != nil else { return [] }
        log.error("\(left.count) texts could not be saved")
        return left.map(\.text)
    }

    /// Written on the history queue and read after it.
    private final class Claim: @unchecked Sendable { var details: HistoryStore.Details? }

    // MARK: One dictation

    private func transcribe(_ job: Job) async {
        let result: Result<String, Failure>
        do {
            let text = try await text(job)
            result = .success(environment.words().apply(text))
        } catch { result = .failure(Failure(error)) }
        // A failure is only final once the recording is complete.
        while !job.closed, !job.cancelled { try? await Task.sleep(for: .milliseconds(20)) }
        guard !job.cancelled else { return }
        if job.recorder.total == 0 {
            let id = job.id
            // Tried again after a failure. Until then the entry says "Recording" and cannot be deleted.
            _ = await save(id) { try $0.discard(id) }
            let reason = job.fileProblem.map { $0 + "." } ?? job.microphoneNotice?.message ?? "No sound came from the microphone."
            tell(job, .nothingRecorded(reason))
            return finish(job, .failure(.local(reason)), nil)
        }
        // The speech helper ends with the app, so its reason would be misleading. The entry says the same as after a crash.
        if isQuitting, case .failure = result {
            _ = await save(job.id, .failure(.local(HistoryStore.interrupted)), job.details)
            return finish(job, result, nil)
        }
        // Into history first: whatever happens while pasting, the text is safe.
        let isSaved = await save(job.id, result, job.details)
        if isSaved, case .success = result, job.fileProblem == nil { problem = nil }
        let previous = lastDelivery
        let delivery = Task { @MainActor in
            await previous?.value
            await self.deliver(job, result, isSaved)
        }
        lastDelivery = delivery
        await delivery.value
    }

    private func deliver(_ job: Job, _ result: Result<String, Failure>, _ isSaved: Bool) async {
        let early = job.fileProblem.map { $0 + "." }
        switch result {
        case .success(let text) where text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            tell(job, job.usesThisMac ? .usedThisMac(.noSpeech(early: early)) : .noSpeech(early: early))
            finish(job, result, nil)
        case .success(let text):
            lastText = text
            var delivery: Delivery?
            if !job.dismissed, !isQuitting {
                job.isDelivering = true
                // The box stays until the result is known. If an app hangs, it leaves and the checks go on behind it.
                Task {
                    try? await Task.sleep(for: .seconds(environment.takenDelay))
                    guard shown === job, box.mode == .processing else { return }
                    // Older news now would look like the result, which is still open.
                    shown = nil
                    keepForLater()
                    box.mode = .hidden
                }
                delivery = await environment.deliver(text, await job.focus?.value) { [weak self] in
                    // Later, because the other app is waiting for this to return.
                    Task { @MainActor in self?.showPasted(job) }
                }
            }
            let message = BoxMessage.delivered(delivery, text, isSaved: isSaved, early: early)
            if job.usesThisMac {
                let message = BoxMessage.usedThisMac(message)
                // Not so important that it cuts the check mark short.
                if box.mode == .pasted, waiting == nil, !message.isProblem { waiting = message } else { tell(job, message) }
            } else if let message { tell(job, message) }
            finish(job, result, delivery)
        case .failure(let failure):
            environment.play(.problem)
            tell(job, .failed(failure, isSaved: isSaved, early: early))
            finish(job, result, nil)
        }
    }

    private func text(_ job: Job) async throws -> String {
        var route: Route
        do { route = try await environment.connection.route() } catch {
            setConnection(job, Failure(error).note)
            throw error
        }
        var standIn = await standIn(for: route)
        job.usesThisMac = route.isStandIn
        // A server that is off may not even refuse. Until it answers, that counts as no connection.
        setTrouble(job, .timedOut)
        while true {
            let client = route.client
            let live = LiveSession(id: job.id, source: job.recorder, client: client, timing: environment.transcription.timing(hasStandIn: standIn != nil)) { [weak self, weak job] event in
                let time = uptime()
                Task { @MainActor in
                    // Late news from a server that was given up.
                    guard let self, let job, job.client === client else { return }
                    self.handle(event, job, time)
                }
            }
            job.live = live
            job.client = client
            switch await live.run() {
            case .final(let text): return text
            case .cancelled: throw Failure.cancelled
            case .gaveUp(let failure):
                // From here on, somebody does all of it again.
                job.processed = 0
                if shown === job { box.isFinishing = false }
                guard failure.isAway, let mac = standIn else { return try await upload(job, route, standIn, after: failure) }
                // The whole recording again, and its text replaces everything from before.
                log.info("this Mac takes over \(job.id)")
                route = Route(mac, isStandIn: true)
                standIn = nil
                job.usesThisMac = true
            }
        }
    }

    /// This Mac, unless it does the work already.
    private func standIn(for route: Route) async -> ServerClient? {
        let mac = await environment.connection.standIn()
        return mac === route.client ? nil : mac
    }

    /// When live mode could not finish.
    private func upload(_ job: Job, _ route: Route, _ standIn: ServerClient?, after failure: Failure) async throws -> String {
        log.info("live mode ended early for \(job.id)")
        // An upload would fail in the same way.
        if [.notConfigured, .wrongToken, .insecureBlocked, .notOurServer, .wrongCertificate].contains(failure) {
            setConnection(job, failure.note)
            throw failure
        }
        if current === job { setConnection(job, "Text comes when you stop") }
        try await Transcription.waitForEnd(job.recorder)
        guard job.recorder.total != 0 else { return "" }
        let deadline = (job.stopped ?? uptime()) + environment.transcription.timing.retryAfterEnd
        // The time is up, and there is still nothing to upload to.
        if uptime() >= deadline, [.refused, .unreachable, .hostNotFound, .localNetworkBlocked, .helperNotReady].contains(failure) { throw failure }
        // Whether the upload gets through is open, so the note about the outage stays.
        job.connectionNote = nil
        refreshNote(job)
        // Outages are retried until the deadline. An error of the model ends the upload at once, so a
        // broken server gets this one more chance, not a series of them.
        return try await environment.transcription.upload(file: paths.recording(job.id), copies: paths.copies, route: route, standIn: standIn,
                                                          deadline: deadline) { [weak self, weak job] event in
            let time = uptime()
            Task { @MainActor in
                guard let self, let job else { return }
                switch event {
                case .uploadProgress(let processed, let total):
                    self.setConnection(job, nil)
                    if self.shown === job { self.box.progress.update(processed: processed, total: total, at: time) }
                case .waiting(let failure): self.setTrouble(job, failure)
                case .standIn: job.usesThisMac = true
                case .uploading, .live: break
                }
            }
        }
    }

    private func finish(_ job: Job, _ result: Result<String, Failure>, _ delivery: Delivery?) {
        if let activity = job.activity { ProcessInfo.processInfo.endActivity(activity) }
        jobs.removeAll { $0 === job }
        isProcessing = jobs.contains { $0 !== current }
        if shown === job {
            if box.mode == .processing { hideBox() }
            shown = nil
        } else if shown == nil, box.mode == .hidden {
            showWaiting()
        }
        onFinished?(job.id, result, delivery)
    }

    // MARK: Updates

    private func handle(_ update: Recorder.Update, _ job: Job) {
        switch update {
        case .level(let samples, let level):
            playStart(job)
            guard shown === job, box.mode == .recording else { return }
            box.heard(samples: samples, level)
        case .notice(let notice):
            job.microphoneNotice = notice
            refreshNote(job)
        case .failed(let text):
            job.fileProblem = "Recording stopped early: \(text)"
            problem = job.fileProblem
            refreshNote(job)
            log.error("recording file failed for \(job.id)")
            if current === job { stop() }
        }
    }

    private func handle(_ event: LiveEvent, _ job: Job, _ time: TimeInterval) {
        switch event {
        case .connected(let modelLoaded):
            setConnection(job, nil)
            if !modelLoaded {
                job.loadingSince = uptime()
                refreshAfterTrouble(job)
            }
        case .disconnected(let failure):
            setTrouble(job, failure)
        case .partial(_, let processed, let text):
            setConnection(job, nil, isLoading: processed == 0)
            job.processed = processed
            if shown === job, processed >= job.shownUpTo {
                job.shownUpTo = processed
                box.show(words: environment.words().apply(text))
            }
        case .progress(let processed, let total):
            setConnection(job, nil, isLoading: processed == 0)
            if shown === job { box.progress.update(processed: processed, total: total, at: time) }
        }
    }

    private func troubleNote(_ job: Job) -> String? {
        guard let trouble = job.trouble, let since = job.troubleSince, uptime() - since >= environment.troubleDelay else { return nil }
        let isRecording = current === job
        let cause: String
        switch trouble {
        case .busy: cause = "Busy"
        case .server: cause = "Problem"
        case _ where job.client?.isHelper == true: cause = "Not ready"
        default: cause = isRecording ? "Offline" : "No connection"
        }
        return cause + (isRecording ? ", recording is safe" : ", trying again")
    }

    /// Only if the first words are late.
    private func loadingNote(_ job: Job) -> String? {
        guard let since = job.loadingSince, uptime() - since >= environment.troubleDelay else { return nil }
        return current === job ? "Loading, keep talking" : "Loading the model"
    }

    private func refreshAfterTrouble(_ job: Job) {
        Task {
            try? await Task.sleep(for: .seconds(environment.troubleDelay + 0.02))
            refreshNote(job)
        }
    }

    private func setTrouble(_ job: Job, _ failure: Failure) {
        // A connection that broke again at once does not start the wait anew.
        if let connectedAt = job.connectedAt, uptime() - connectedAt > environment.troubleDelay / 3 { job.troubleSince = nil }
        job.connectedAt = nil
        job.trouble = failure
        job.connectionNote = nil
        job.loadingSince = nil
        if job.troubleSince == nil {
            job.troubleSince = uptime()
            refreshAfterTrouble(job)
        }
        refreshNote(job)
    }

    /// The server answered, or gave a reason that waiting does not change.
    /// `isLoading`: it has not worked on the audio yet, so if it was loading its model, it still is.
    private func setConnection(_ job: Job, _ note: String?, isLoading: Bool = false) {
        if job.connectedAt == nil { job.connectedAt = uptime() }
        job.trouble = nil
        job.connectionNote = note
        if !isLoading { job.loadingSince = nil }
        refreshNote(job)
    }

    private func refreshNote(_ job: Job) {
        guard shown === job else { return }
        if let passing, passing.until <= uptime() { self.passing = nil }
        // After the stop, the microphone does not matter any more.
        let microphone = current === job ? job.microphoneNotice : nil
        let note = passing?.message.note ?? job.fileProblem.map { _ in "Recording stopped early" } ?? microphone?.note
            ?? troubleNote(job) ?? job.connectionNote ?? loadingNote(job)
        if box.note != note { box.note = note }
    }

    private func refreshLater() {
        Task {
            try? await Task.sleep(for: .seconds(environment.noteTime + 0.05))
            if let shown { refreshNote(shown) }
        }
    }

    /// A message about a dictation. If the box already belongs to another one, it appears there for a moment.
    private func tell(_ job: Job, _ message: BoxMessage) {
        guard !job.dismissed || message.isProblem else { return }
        if let shown, shown !== job {
            // There is room for one. Trouble goes first.
            if passing?.message.isProblem == true, !message.isProblem { return wait(message) }
            keepForLater()
            passing = (message, uptime() + environment.noteTime)
            refreshNote(shown)
            refreshLater()
        } else {
            keepForLater()
            // Trouble that has only just appeared comes back after harmless news.
            if waiting == nil, !message.isProblem, case .message(let old) = box.mode, old.isProblem, uptime() - messageShown < 2 {
                waiting = old.asEarlier ?? old
            }
            show(message)
        }
    }

    /// Ends the display of a dictation, but not of a message that nobody had time to read.
    private func hideBox() {
        shown = nil
        keepForLater()
        showWaiting()
    }

    private func keepForLater() {
        if let passing, passing.until - uptime() > 0.3 { wait(passing.message) }
        passing = nil
    }

    private func wait(_ message: BoxMessage) {
        guard let earlier = message.asEarlier, waiting?.isProblem != true || earlier.isProblem else { return }
        waiting = earlier
    }

    private func showWaiting() {
        guard let message = waiting else { box.mode = .hidden; return }
        waiting = nil
        show(message)
    }

    /// The check mark. It always belongs to this dictation, and older news comes after it.
    /// To drop it, let this call `hideBox` and remove `Mode.pasted`.
    private func showPasted(_ job: Job) {
        guard shown === job, box.mode == .processing else { return }
        keepForLater()
        show(.pasted, seconds: environment.pastedTime)
    }

    /// Shows a message that belongs to no dictation, such as a missing permission.
    public func announce(_ message: BoxMessage) {
        guard !isRecording else { return }
        show(message)
    }

    /// The Copy button of a message about a text that was not pasted.
    public func copyText() {
        guard case .message(let message) = box.mode, let text = message.copy else { return }
        environment.copy(text)
        show(.copied, seconds: environment.pastedTime)
    }

    private func show(_ message: BoxMessage) {
        let seconds = message.copy == nil ? message.seconds : max(environment.copyTime(), message.isProblem ? message.seconds : 0)
        show(.message(message), seconds: seconds, holds: message.needsReading)
    }

    /// `holds`: the time stands still while the pointer is on the box.
    private func show(_ mode: BoxModel.Mode, seconds: TimeInterval, holds: Bool = false) {
        messageCount += 1
        messageShown = uptime()
        let count = messageCount
        shown = nil
        box.isHeld = false
        box.mode = mode
        Task {
            var left = seconds
            while left > 0, messageCount == count {
                let begin = uptime()
                try? await Task.sleep(for: .seconds(holds ? min(left, 0.1) : left))
                if !holds || !box.isHeld { left -= uptime() - begin }
            }
            if messageCount == count { showWaiting() }
        }
    }

    // MARK: History

    /// Returns whether it is written. If not, it is tried again later.
    private func save(_ id: UUID, _ result: Result<String, Failure>, _ details: HistoryStore.Details) async -> Bool {
        let isSaved = await save(id) { store in
            switch result {
            case .success(let text): try store.finish(id, text: text, details)
            case .failure(let failure): try store.fail(id, problem: failure.message, details)
            }
        }
        // Not if it was written meanwhile.
        if !isSaved, unsaved[id] != nil, case .success(let text) = result, !text.allSatisfy(\.isWhitespace) {
            unsavedTexts[id] = .init(id: id, text: text, details: details)
        }
        return isSaved
    }

    private func save(_ id: UUID, _ write: @escaping Write) async -> Bool {
        guard let failure = await attempt(write) else { forget(id); return true }
        unsaved[id] = write
        log.error("history write failed for \(id)")
        historyProblem = "History could not be saved. \(failure) Trying again."
        problem = historyProblem
        if retrying == nil {
            retrying = Task {
                var count = 0
                while !unsaved.isEmpty {
                    try? await Task.sleep(for: .seconds(environment.historyRetry[min(count, environment.historyRetry.count - 1)]))
                    count += 1
                    await writeUnsaved()
                }
                retrying = nil
            }
        }
        return false
    }

    private func writeUnsaved() async {
        for (id, write) in unsaved where await attempt(write) == nil { forget(id) }
        if unsaved.isEmpty, historyProblem != nil {
            if problem == historyProblem { problem = nil }
            historyProblem = nil
        }
    }

    private func forget(_ id: UUID) { (unsaved[id], unsavedTexts[id]) = (nil, nil) }

    /// Runs one write in its turn. Returns what went wrong.
    private func attempt(_ write: @escaping Write) async -> String? {
        let store = store
        return await withCheckedContinuation { continuation in
            storeQueue.async {
                do { try write(store); continuation.resume(returning: nil) } catch { continuation.resume(returning: Failure(error).message) }
            }
        }
    }

    /// History writes run in order on their own queue and never hold up a recording.
    private func store(_ action: @escaping Write) {
        let store = store
        storeQueue.async { [weak self] in
            do { try action(store) } catch {
                let message = Failure(error).message
                Task { @MainActor in self?.problem = message }
            }
        }
    }

    private func storeAndWait(_ action: @escaping Write) async {
        store(action)
        await withCheckedContinuation { continuation in storeQueue.async { continuation.resume() } }
    }
}
