import Foundation

/// What this Mac knows about the time.
struct Moment {
    /// The clock, in seconds since 1970. It can be wrong by years and jump at any time.
    var wall: Double
    /// Seconds since the Mac was started, also those asleep. Never jumps.
    var ran: Double
    /// Another one after each start of the Mac.
    var boot: String

    static let bootID: String = {
        var id = [CChar](repeating: 0, count: 64), size = id.count
        return sysctlbyname("kern.bootsessionuuid", &id, &size, nil, 0) == 0 ? String(cString: id) : ""
    }()
    static func now() -> Moment {
        Moment(wall: Date().timeIntervalSince1970, ran: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9, boot: bootID)
    }
}

/// The time that texts and audio expire by. A wrong clock cannot move it while the Mac is on. Only the clock knows how long the
/// Mac was off, so that only counts once it is proven.
struct HistoryClock: Equatable, Codable {
    static let proof: Double = 1800
    static let tolerance: Double = 3600
    private static let maximumSessions = 1000

    /// A place on this time: seconds after a start of the Mac, or before it. It stays right when time off before that start is added later.
    struct Mark: Equatable, Codable {
        var session: Int, at: Double
        var stored: String { "\(session) \(at)" }
        init(_ session: Int, _ at: Double) { (self.session, self.at) = (session, at) }
        init?(stored: String) {
            let parts = stored.split(separator: " ")
            guard parts.count == 2, let session = Int(parts[0]), let at = Double(parts[1]), at.isFinite else { return nil }
            self.init(session, at)
        }
    }

    /// When the Mac was started, on this time. The first one has the number `first`.
    private var sessions: [Double], first = 0
    /// Of the running session: its ID, the counter at the first look, and now.
    private var boot: String, started: Double, ran: Double
    /// The clock now, and what it would say if it had only gone on since the time off was proven.
    private var wall: Double, own: Double
    /// Time off that is not proven. `from`: the clock when the Mac was last on, the lower and the higher one if `own` and `wall`
    /// did not agree. `claimed`: what it said after the start. `session`: the time off was before that one, or later.
    private struct Off: Equatable, Codable {
        var low, high, claimed: Double, session: Int
        /// The higher one counts, unless this clock shows that it was ahead. Nil for a clock that is behind.
        func time(until clock: Double) -> Double? {
            [high, low].first { clock >= $0 - HistoryClock.tolerance }.map { max(0, clock - $0) }
        }
    }
    private var off: Off?
    /// Files that expire as a whole, and when each was first seen.
    private var files: [String: Mark] = [:]

    init(_ now: Moment) { (sessions, boot, started, ran, wall, own) = ([0], now.boot, now.ran, now.ran, now.wall, now.wall) }

    private var session: Int { first + sessions.count - 1 }
    private var on: Double { ran - started }
    private func place(_ mark: Mark) -> Double { sessions[min(max(mark.session - first, 0), sessions.count - 1)] + mark.at }
    private mutating func add(_ time: Double, before session: Int) {
        for index in max(session - first, 0)..<sessions.count { sessions[index] += time }
    }

    mutating func look(_ now: Moment) {
        if now.boot == boot, now.ran >= ran {
            own += now.ran - ran
            (ran, wall) = (now.ran, now.wall)
        } else {
            var (low, high, before) = (min(own, wall), max(own, wall), session + 1)
            // One that is behind in the end is no sign of anything.
            if wall < own { low = own }
            if let off {
                // The lower of two clocks counts, so that one wrong clock does no harm. If one of them is no later than before the
                // time off, nobody knows whether that was before or after the last start. Then what was made since loses nothing.
                let clock = min(off.claimed, now.wall - on), gone = off.time(until: clock) ?? 0
                if gone > 0 { add(gone, before: off.session) } else { before = off.session }
                (low, high) = gone > 0 ? (clock + on, clock + on) : (off.low + on, off.high + on)
            }
            sessions.append(sessions[sessions.count - 1] + on)
            if sessions.count > Self.maximumSessions { sessions.removeFirst(); first += 1 }
            (boot, started, ran, wall, own) = (now.boot, now.ran, now.ran, now.wall, now.wall)
            off = Off(low: low, high: high, claimed: now.wall, session: before)
        }
        // The clock now, not at the start: macOS may have corrected it since. One that is behind may still be.
        if let off, on >= Self.proof, let gone = off.time(until: wall - on) {
            add(gone, before: off.session)
            self.off = nil
            own = wall
        }
    }

    /// Whether the clock may still be wrong after a start.
    var isInDoubt: Bool { off != nil && on < Self.proof }
    var now: Mark { Mark(session, on) }
    /// For something that ended at a date of the clock. One that is ahead counts as now.
    func mark(_ date: Date) -> Mark { Mark(session, on - max(0, wall - date.timeIntervalSince1970)) }
    func later(_ one: Mark, _ other: Mark) -> Mark { place(one) >= place(other) ? one : other }
    func hasPassed(_ seconds: Double, since mark: Mark) -> Bool { place(now) - place(mark) >= seconds }

    mutating func see(files names: [String]) { files = Dictionary(uniqueKeysWithValues: names.map { ($0, files[$0] ?? now) }) }
    func hasPassed(_ seconds: Double, file name: String) -> Bool { files[name].map { hasPassed(seconds, since: $0) } ?? false }
}
