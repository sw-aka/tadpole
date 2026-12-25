import Foundation

public enum LiveEvent: Equatable, Sendable {
    case connected(modelLoaded: Bool)
    case disconnected(Failure)
    case partial(received: Int, processed: Int, text: String)
    case progress(processed: Int, total: Int)
}

public enum LiveOutcome: Equatable, Sendable {
    case final(String)
    /// Live mode cannot finish this recording. The file is still complete, so it can be uploaded.
    case gaveUp(Failure)
    case cancelled
}

public struct LiveTiming: Sendable {
    /// Waits between connection attempts; the last one repeats.
    public var backoff: [TimeInterval] = [0.5, 1, 2, 5]
    /// How long to wait for `ready` on a new socket.
    public var readyTimeout: TimeInterval = 10
    public var pingInterval: TimeInterval = 5
    /// A socket without any message or pong for this long is dead.
    public var silenceTimeout: TimeInterval = 15
    /// After the recording ended, connections that fail are only replaced for this long. Fixed: nothing extends it.
    public var retryAfterEnd: TimeInterval = 45
    /// This many `model` or `internal` errors without progress in between end live mode. More attempts would fail in the same way.
    public var serverErrorLimit = 2
    /// After the recording ended, this often busy ends live mode: an upload may still get through.
    public var busyLimitAfterEnd = 3
    /// After `finish`, longest wait without the server getting any further. Covers a slow model load.
    public var resultTimeout: TimeInterval = 120
    /// The server being away for this long ends live mode, so that this Mac can take over. nil if it cannot.
    public var awayLimit: TimeInterval?
    public init() {}
}

/// Streams one recording to the server while it grows. It only reads from the file, so nothing here can
/// slow down or stop the recording. After a drop it reconnects and continues where the server says.
public actor LiveSession {
    private let id: UUID
    private let source: AudioSource
    private let client: ServerClient
    private let timing: LiveTiming
    private let onEvent: @Sendable (LiveEvent) -> Void

    private static let frame = sampleRate / 10
    private static let catchUpFrame = sampleRate

    private var socket: URLSessionWebSocketTask?
    private var ready = false
    private var position = 0
    private var finishSent = false
    /// Stays true when a rewind makes it necessary to send `finish` again.
    private var finishedOnce = false
    private var lastHeard = uptime()
    private var lastProgress = uptime()
    /// Highest `processed` so far, over all connections. Only passing it counts as progress, because the
    /// server repeats its position after every reconnect.
    private var furthest = 0
    /// The same for the current connection. A server that lost the recording begins again at 0.
    private var reached = 0
    private var serverErrors = 0
    private var busyAfterEnd = 0
    private var endedAt: TimeInterval?
    private var cancelled = false
    /// Since when the server does not answer.
    private var away: TimeInterval?

    private enum AttemptEnd { case final(String), dropped(Failure), hopeless(Failure) }

    public init(id: UUID, source: AudioSource, client: ServerClient, timing: LiveTiming = LiveTiming(),
                onEvent: @escaping @Sendable (LiveEvent) -> Void) {
        self.id = id
        self.source = source
        self.client = client
        self.timing = timing
        self.onEvent = onEvent
    }

    public func run() async -> LiveOutcome {
        var failures = 0
        away = uptime()
        while !cancelled, !Task.isCancelled {
            let before = furthest
            let end = await attempt()
            if cancelled || Task.isCancelled { break }
            switch end {
            case .final(let text): return .final(text)
            case .hopeless(let failure): return .gaveUp(failure)
            case .dropped(let failure):
                client.lost()
                away = failure.isAway ? away ?? uptime() : nil
                onEvent(.disconnected(failure))
                if isAwayTooLong { return .gaveUp(failure) }
                if failure == .busy, source.total != nil { busyAfterEnd += 1 }
                if serverErrors >= timing.serverErrorLimit || busyAfterEnd >= timing.busyLimitAfterEnd || isOverdue { return .gaveUp(failure) }
                failures = furthest > before ? 1 : failures + 1
                if await pause(timing.backoff[min(failures, timing.backoff.count) - 1]) { failures = 0 }
                if isOverdue || isAwayTooLong { return .gaveUp(failure) }
            }
        }
        return .cancelled
    }

    /// Tells the server to forget the recording and ends `run`.
    public func cancel() async {
        cancelled = true
        guard let socket else { return }
        if ready { try? await socket.send(.string(ClientMessage.cancel.json)) }
        socket.cancel(with: .normalClosure, reason: nil)
    }

    /// Whether the time for retries after the end of the recording is used up.
    private var isOverdue: Bool {
        guard source.total != nil else { return false }
        if endedAt == nil { endedAt = uptime() }
        return uptime() - endedAt! >= timing.retryAfterEnd
    }

    private var isAwayTooLong: Bool {
        guard let limit = timing.awayLimit, let away else { return false }
        return uptime() - away >= limit
    }

    /// Waits before the next attempt, but not past the end of the recording: then the user is waiting too.
    /// Returns whether the recording ended meanwhile.
    private func pause(_ seconds: TimeInterval) async -> Bool {
        let until = uptime() + seconds
        let wasRunning = source.total == nil
        while uptime() < until, !cancelled, !Task.isCancelled {
            if wasRunning, source.total != nil { return true }
            if isOverdue || isAwayTooLong { return false }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return false
    }

    private func attempt() async -> AttemptEnd {
        let task: URLSessionWebSocketTask
        do {
            try await client.prepare(timeout: 2)
            // The timeout also limits silence on an open socket, so it stays above `silenceTimeout`.
            task = client.session.webSocketTask(with: try client.request("/v1/live", timeout: 60, isSocket: true))
        } catch {
            let failure = Failure(error)
            return failure.mayPass || failure == .localNetworkBlocked ? .dropped(failure) : .hopeless(failure)
        }
        // A long dictation's whole live text arrives in one message.
        task.maximumMessageSize = 16 << 20
        socket = task
        ready = false
        finishSent = false
        finishedOnce = false
        reached = 0
        lastHeard = uptime()
        lastProgress = uptime()
        task.resume()
        let end = await withTaskGroup(of: AttemptEnd?.self) { group in
            group.addTask { await self.receive(task) }
            group.addTask { await self.send(task) }
            group.addTask { await self.watch(task) }
            var first: AttemptEnd?
            while first == nil, let next = await group.next() { first = next }
            task.cancel(with: .normalClosure, reason: nil)
            group.cancelAll()
            return first ?? .dropped(.connectionLost)
        }
        socket = nil
        return end
    }

    // MARK: Receiving

    private func receive(_ task: URLSessionWebSocketTask) async -> AttemptEnd? {
        while true {
            let data: Data
            do {
                switch try await task.receive() {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: continue
                }
            } catch { return closed(task, error) }
            lastHeard = uptime()
            away = nil
            guard let message = ServerMessage(data) else { return .dropped(.notOurServer) }
            if let end = handle(message) { return end }
        }
    }

    private func handle(_ message: ServerMessage) -> AttemptEnd? {
        switch message {
        case .ready(let received, let modelLoaded):
            // Lower than before means the server forgot the recording: it gets everything again.
            position = min(received, source.available)
            ready = true
            onEvent(.connected(modelLoaded: modelLoaded))
        case .rewind(let received):
            position = min(received, source.available)
            finishSent = false
        case .partial(let received, let processed, let text):
            advance(to: processed)
            onEvent(.partial(received: received, processed: processed, text: text))
        case .progress(let processed, let total):
            advance(to: processed)
            onEvent(.progress(processed: processed, total: total))
        case .final(let text, let samples):
            // A result for less audio than we have would silently lose words. Upload the file instead.
            guard let total = source.total, samples == total else {
                return .hopeless(.server(code: "incomplete", message: "The result did not cover the whole recording."))
            }
            return .final(text)
        case .error(let code, let text, let retryable):
            if code == "model" || code == "internal" { serverErrors += 1 }
            let failure = code == "busy" ? Failure.busy : .server(code: code, message: text)
            return retryable || code == "replaced" ? .dropped(failure) : .hopeless(failure)
        case .unknown: break
        }
        return nil
    }

    private func advance(to processed: Int) {
        if processed > furthest {
            furthest = processed
            serverErrors = 0
        }
        guard processed > reached else { return }
        reached = processed
        lastProgress = uptime()
    }

    private func closed(_ task: URLSessionWebSocketTask, _ error: Error) -> AttemptEnd {
        if !ready, let status = (task.response as? HTTPURLResponse)?.statusCode, status != 101 {
            switch status {
            case 401:
                let failure = client.failure(Failure.wrongToken)
                return failure.mayPass ? .dropped(failure) : .hopeless(failure)
            case 429, 500...599: return .dropped(.busy)
            default: return .hopeless(.notOurServer)
            }
        }
        let failure = client.failure(error, task.originalRequest?.url)
        switch failure {
        case .insecureBlocked, .wrongCertificate: return .hopeless(failure)
        case .cancelled, .local: return .dropped(.connectionLost)
        default: return .dropped(failure)
        }
    }

    // MARK: Sending

    private func send(_ task: URLSessionWebSocketTask) async -> AttemptEnd? {
        do {
            try await task.send(.string(ClientMessage.start(id: id).json))
            while !Task.isCancelled {
                let total = source.total
                let waiting = source.available - position
                if !ready || (waiting < Self.frame && total == nil) {
                    try await Task.sleep(for: .milliseconds(20))
                } else if waiting > 0 {
                    let offset = position
                    // Small frames while live, larger ones to catch up after a drop.
                    let count = min(waiting, waiting > Self.frame * 5 ? Self.catchUpFrame : Self.frame)
                    let pcm: Data
                    do { pcm = try source.read(offset: offset, count: count) } catch { return .hopeless(Failure(error)) }
                    // Move on before sending: a rewind that arrives meanwhile must not be overwritten.
                    position = offset + count
                    try await task.send(.data(ClientMessage.audio(offset: offset, pcm: pcm)))
                } else if let total, !finishSent {
                    finishSent = true
                    if !finishedOnce { lastProgress = uptime() }
                    finishedOnce = true
                    try await task.send(.string(ClientMessage.finish(samples: total).json))
                } else {
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            return nil
        } catch {
            // The receiver knows better why the socket closed, and may still hold the final text.
            try? await Task.sleep(for: .seconds(1))
            return Task.isCancelled ? nil : .dropped(.connectionLost)
        }
    }

    // MARK: Dead link detection

    private func watch(_ task: URLSessionWebSocketTask) async -> AttemptEnd? {
        let started = uptime()
        var lastPing = uptime()
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
            let now = uptime()
            // Notes the end of the recording as soon as it happens, also while an attempt goes on.
            _ = isOverdue
            if !ready {
                if now - started > timing.readyTimeout || isAwayTooLong { return .dropped(.timedOut) }
                continue
            }
            if now - lastHeard > timing.silenceTimeout {
                away = lastHeard
                return .dropped(.connectionLost)
            }
            if finishSent, now - lastProgress > timing.resultTimeout { return .hopeless(.timedOut) }
            if now - lastPing > timing.pingInterval {
                lastPing = now
                task.sendPing { [weak self] error in
                    guard error == nil else { return }
                    Task { await self?.heard() }
                }
            }
        }
        return nil
    }

    private func heard() { lastHeard = uptime() }
}

/// Seconds on a clock that nobody can set. It stands still while the Mac sleeps.
public func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
