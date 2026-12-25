import Foundation

/// Fraction done and time left, from the server's progress messages. A countdown to look at, not a measurement:
/// - `tick`, once a second, is the only thing that changes the time shown. It falls about as fast as the clock, and faster or
///   slower while it is not right: the more it is wrong, the faster. So an error is gone before the end, without a jump.
/// - It only jumps up, when the reports have said for three ticks that the wait is clearly longer.
/// - Without reports it stops at two thirds of what the last one said. So it never reaches the end by itself.
public struct ProgressEstimator: Equatable, Sendable {
    public private(set) var fraction: Double?
    /// What to show. Nil until a tick finds an estimate.
    public internal(set) var secondsLeft: Double?
    /// Between the last two reports that moved, for a bar that moves evenly.
    public private(set) var pace = 0.0

    private struct Report: Equatable { let time: TimeInterval, done: Double }
    private struct Estimate: Equatable { let time: TimeInterval, left: Double }
    private var last: Report?
    /// When the bar moved last.
    private var moved: TimeInterval?
    /// Work and time so far. What is long ago counts less, so a Mac that gets busy is noticed. With rare reports or much time
    /// left it counts for longer, because one slow piece of a long file says little about the rest.
    private var work = 0.0, span = 0.0
    /// The usual time between two reports.
    private var usual: Double?
    private static let memory = 10.0
    private var estimate: Estimate?
    private var ticked: TimeInterval?
    private var longer = 0

    public init() {}

    public mutating func update(processed: Int, total: Int, at time: TimeInterval) {
        guard total > 0 else { return }
        let done = Double(min(max(processed, 0), total))
        // Never move backwards when a resumed connection reports an older position.
        let part = max(fraction ?? 0, done / Double(total))
        if part != fraction {
            pace = moved.map { time - $0 } ?? 0
            moved = time
            fraction = part
        }
        guard let last, done >= last.done else { last = Report(time: time, done: done); return }
        // A stall counts when it is over. Until then, `tick` holds the time.
        guard done > last.done, time > last.time else { return }
        self.last = Report(time: time, done: done)
        // The work starts after the first report: before it, the file may have waited for another one or for the model.
        guard last.done > 0 || work > 0 else { return }
        // A pause is no slow work. It would make minutes out of seconds.
        let gap = time - last.time, took = min(gap, max(1.5, 3 * (usual ?? gap)))
        usual = usual.map { $0 * 0.8 + took * 0.2 } ?? took
        let fading = exp(-took / max(Self.memory, 5 * (usual ?? 0), (estimate?.left ?? 0) / 4))
        work = work * fading + done - last.done
        span = span * fading + took
        // The first reports say little.
        let left = Double(total) - done
        guard estimate != nil || span >= 10 || (span >= 0.99 && work >= 0.03 * (work + left)) else { return }
        estimate = Estimate(time: time, left: left * span / work)
    }

    /// Once a second while the time can be seen.
    public mutating func tick(at time: TimeInterval) {
        let passed = max(0, time - (ticked ?? time))
        ticked = time
        guard let estimate else { return }
        let least = estimate.left / 1.5, expected = max(least, estimate.left - max(0, time - estimate.time))
        guard let shown = secondsLeft else {
            // Right before the end, "Transcribing" stays. Another text would only flash.
            if expected >= Self.almost { secondsLeft = expected.rounded() }
            return
        }
        let ratio = shown / max(expected, 1), speed = abs(shown - expected) <= 1 ? 1 : max(ratio * ratio, 1 / 1.5)
        let next = max(shown - passed * speed, min(shown, least))
        // Back from "Almost done" only for a wait that is really long again.
        longer = expected > max(next * 1.5 + 3, shown <= Self.almost ? 10 : 0) ? longer + 1 : 0
        if longer >= 3 {
            longer = 0
            secondsLeft = expected.rounded()
        } else {
            secondsLeft = next
        }
    }

    private static let almost = 2.5

    /// Whole seconds at the end, steps of five before, then minutes. These begin at 90 s: "2 min" for 61 s would be twice the truth,
    /// and "60 s" would come a second later.
    public static func text(secondsLeft: Double?) -> String? {
        guard let seconds = secondsLeft else { return nil }
        if seconds < almost { return "Almost done" }
        if seconds < 20.5 { return "About \(Int(seconds.rounded())) s left" }
        if seconds <= 90 { return "About \(Int((seconds / 5).rounded(.up)) * 5) s left" }
        return "About \(Int((seconds / 60).rounded())) min left"
    }
}
