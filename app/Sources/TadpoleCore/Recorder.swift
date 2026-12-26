import Foundation

public enum AudioInputEvent: Sendable {
    /// Mono samples at the given rate.
    case audio([Float], rate: Double)
    /// Audio is missing for this long, for example while switching microphones.
    case gap(seconds: Double)
    /// Something to tell the user, or nil when it is solved.
    case notice(AudioNotice?)
}

/// One microphone (or test file) for one recording. Calls must return at once; the work happens elsewhere.
public protocol AudioInput: AnyObject, Sendable {
    func start(_ handler: @escaping @Sendable (AudioInputEvent) -> Void)
    /// Stops and calls `done` after the last event was delivered.
    func stop(_ done: @escaping @Sendable () -> Void)
}

/// Writes one input into one file. All work happens on its own queue; it never waits for the network.
public final class Recorder: AudioSource, @unchecked Sendable {
    public enum Update: Sendable {
        /// Length so far and loudness from 0 to 1.
        case level(samples: Int, Float)
        case notice(AudioNotice?)
        /// The file cannot be written any more, with a short reason. What is already there is kept.
        case failed(String)
    }

    private let url: URL
    private let input: AudioInput
    private let queue = DispatchQueue(label: "tadpole.recorder", qos: .userInitiated)
    private let onUpdate: @Sendable (Update) -> Void
    private let makeFile: @Sendable (URL) throws -> RecordingFile
    private let lock = NSLock()
    private var file: RecordingFile?
    private var ended = false
    private var broken = false
    private var converter: SampleConverter?
    public static let stopTimeout: TimeInterval = 2

    // Watches the input from its own queue, because a hung audio device blocks the input's queue.
    private let watchQueue = DispatchQueue(label: "tadpole.recorder.watch", qos: .utility)
    private var watchdog: DispatchSourceTimer?
    private let hangTimeout: TimeInterval
    /// Guarded by `lock`, like the next two.
    private var lastSign = uptime()
    private var inputNotice: AudioNotice?
    private var saidHung = false

    public init(url: URL, input: AudioInput, hangTimeout: TimeInterval = 6,
                makeFile: @escaping @Sendable (URL) throws -> RecordingFile = { try RecordingFile(creating: $0) },
                onUpdate: @escaping @Sendable (Update) -> Void) {
        self.hangTimeout = hangTimeout
        self.makeFile = makeFile
        self.url = url
        self.input = input
        self.onUpdate = onUpdate
    }

    public var available: Int { lock.withLock { file }?.available ?? 0 }

    public var total: Int? {
        let (file, ended) = lock.withLock { (self.file, self.ended) }
        return ended ? (file?.total ?? 0) : nil
    }

    public func read(offset: Int, count: Int) throws -> Data {
        guard let file = lock.withLock({ file }) else { throw RecordingFileError.notWAV }
        return try file.read(offset: offset, count: count)
    }

    /// Returns at once. Opening the file and starting the microphone run side by side; audio that arrives
    /// first waits in the queue.
    public func start() {
        queue.async { [self] in
            do {
                let made = try makeFile(url)
                lock.withLock { file = made }
            } catch { fail(error) }
        }
        input.start { [weak self] event in
            guard let self else { return }
            guard self.sign(event) else { return }
            self.queue.async { self.handle(event) }
        }
        lock.withLock { lastSign = uptime() }
        let timer = DispatchSource.makeTimerSource(queue: watchQueue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.checkInput() }
        watchQueue.sync { watchdog = timer }
        timer.resume()
    }

    /// Sound shows that the input is alive, and so do its own explanations, which go before ours. False for one that has to wait.
    private func sign(_ event: AudioInputEvent) -> Bool {
        let now = uptime()
        var isTold = true
        let recovered = lock.withLock {
            switch event {
            case .notice(let notice):
                inputNotice = notice
                switch notice {
                case .missing, .cannotOpen: (lastSign, saidHung) = (now, false)
                case nil, .silent, .hung, .fallback, .lidClosed, .switched:
                    // Another microphone gets a moment to begin. Not more, or several dead ones in turn would put off the message for ever.
                    lastSign = max(lastSign, now - hangTimeout * 2 / 3)
                    // Its name says nothing until it has sound.
                    isTold = !saidHung
                }
                return false
            // Comes just before the sound after a hang. Only the sound shows that it is over.
            case .gap:
                lastSign = now
                return false
            case .audio:
                lastSign = now
                defer { saidHung = false }
                return saidHung
            }
        }
        if recovered { onUpdate(.notice(lock.withLock { inputNotice })) }
        return isTold
    }

    private func checkInput() {
        let isHung = lock.withLock {
            guard !ended, !saidHung, uptime() - lastSign > hangTimeout else { return false }
            switch inputNotice {
            // The input is trying again, and says nothing new until that works.
            case .missing, .cannotOpen: return false
            case nil, .silent, .hung, .fallback, .lidClosed, .switched: saidHung = true
            }
            return true
        }
        if isHung { onUpdate(.notice(.hung)) }
    }

    /// Ends the recording and returns its length in samples.
    public func stop() async -> Int {
        watchQueue.async { self.watchdog?.cancel(); self.watchdog = nil }
        return await withCheckedContinuation { continuation in
            let once = Once { [self] in
                queue.async { [self] in
                    append(converter?.finish() ?? [])
                    converter = nil
                    let file = lock.withLock { self.file }
                    // The server gets the last words before the disk is done, which can take a while. History waits for the disk.
                    do { try file?.finish { lock.withLock { ended = true } } } catch { fail(error) }
                    lock.withLock { ended = true }
                    continuation.resume(returning: file?.available ?? 0)
                }
            }
            input.stop { once.run() }
            // A broken audio device can block Core Audio. The recording must end anyway.
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.stopTimeout) { once.run() }
        }
    }

    private func handle(_ event: AudioInputEvent) {
        guard !lock.withLock({ ended }) else { return }
        switch event {
        case .audio(let samples, let rate):
            if converter?.inputRate != rate {
                append(converter?.finish() ?? [])
                converter = SampleConverter(inputRate: rate)
            }
            append(converter?.convert(samples) ?? [])
            onUpdate(.level(samples: available, Self.loudness(samples)))
        case .gap(let seconds):
            // A little silence keeps the words around the gap apart.
            append(converter?.finish() ?? [])
            converter = nil
            append([Int16](repeating: 0, count: Int(min(max(seconds, 0.2), 1) * Double(sampleRate))))
        case .notice(let notice): onUpdate(.notice(notice))
        }
    }

    private func append(_ samples: [Int16]) {
        guard !broken, let file = lock.withLock({ file }) else { return }
        do { try file.append(samples) } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        guard !broken else { return }
        broken = true
        onUpdate(.failed((error as? RecordingFileError)?.reason ?? error.localizedDescription))
    }

    static func loudness(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let mean = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        guard mean > 0, mean.isFinite else { return 0 }
        // Speech sits between about -50 and -10 dB.
        return max(0, min(1, (10 * log10(mean) + 52) / 42))
    }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?
    init(_ action: @escaping @Sendable () -> Void) { self.action = action }
    func run() {
        let action = lock.withLock { let a = self.action; self.action = nil; return a }
        action?()
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
