import Foundation

/// Gets the text of one recording: live first, then by uploading the finished file.
public struct Transcription: Sendable {
    public enum Event: Equatable, Sendable {
        case live(LiveEvent)
        case uploading
        /// The upload failed and starts again after a moment.
        case waiting(Failure)
        case uploadProgress(processed: Int, total: Int)
        /// This Mac takes over, from the start of the recording.
        case standIn
    }

    public var timing = LiveTiming()
    /// Waits between upload attempts; the last one repeats.
    public var uploadBackoff: [TimeInterval] = [1, 3, 5]
    /// How long to try again when the user asked for a recording to be transcribed once more.
    public var retranscribeRetry: TimeInterval = 5

    /// How long the chosen server may be away before this Mac takes over, if it can.
    public var awayLimit: TimeInterval = 5

    public init() {}

    /// Live mode on `route`. With a stand-in, a dead connection is noticed earlier too.
    func timing(hasStandIn: Bool) -> LiveTiming {
        guard hasStandIn else { return timing }
        var timing = timing
        timing.awayLimit = awayLimit
        timing.pingInterval = min(timing.pingInterval, awayLimit / 2)
        timing.silenceTimeout = min(timing.silenceTimeout, awayLimit + 3)
        return timing
    }

    /// Uploads to the route, and to the stand-in once the server has been away for too long.
    func upload(file: URL, copies: URL, route: Route, standIn: ServerClient?, deadline: TimeInterval, onEvent: @escaping @Sendable (Event) -> Void) async throws -> String {
        do {
            return try await upload(file: file, copies: copies, client: route.client, deadline: deadline, awayLimit: standIn == nil ? nil : awayLimit, onEvent: onEvent)
        } catch let failure as Failure where failure.isAway {
            guard let standIn else { throw failure }
            onEvent(.standIn)
            return try await upload(file: file, copies: copies, client: standIn, deadline: max(deadline, uptime() + retranscribeRetry), onEvent: onEvent)
        }
    }

    /// Tries again until `deadline` (see `uptime`) if the server cannot be reached or is busy. nil: only once.
    /// `awayLimit`: gives up earlier when the server is away for this long. A busy one is there, and worth the wait.
    public func upload(file: URL, copies: URL, client: ServerClient, deadline: TimeInterval?, awayLimit: TimeInterval? = nil,
                       onEvent: @escaping @Sendable (Event) -> Void) async throws -> String {
        var attempts = 0
        var away: TimeInterval? = uptime()
        let answered = LastTime()
        while true {
            onEvent(.uploading)
            do {
                return try await client.transcribe(file: file, copies: copies) { message in
                    guard case .progress(let processed, let total) = message else { return }
                    answered.set()
                    onEvent(.uploadProgress(processed: processed, total: total))
                }
            } catch let failure as Failure {
                let wait = uploadBackoff[min(attempts, uploadBackoff.count - 1)]
                attempts += 1
                away = failure.isAway ? max(away ?? uptime(), answered.value) : nil
                guard failure.mayPass, let deadline, uptime() + wait < deadline else { throw failure }
                if let awayLimit, let away, uptime() + wait >= away + awayLimit { throw failure }
                onEvent(.waiting(failure))
                try await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// Waits until the recording has ended, however early live mode gave up.
    static func waitForEnd(_ source: AudioSource) async throws {
        while source.total == nil { try await Task.sleep(for: .milliseconds(30)) }
    }
}

/// When the server last answered, see `uptime`.
private final class LastTime: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0
    var value: TimeInterval { lock.withLock { time } }
    func set() { lock.withLock { time = uptime() } }
}
