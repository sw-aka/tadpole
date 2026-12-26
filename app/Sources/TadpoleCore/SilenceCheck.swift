import Foundation

/// Notices a microphone that delivers nothing but exact zeros. That means a muted device or a closed lid,
/// never a quiet room. Some devices also send zeros between words, so after the first sound it takes much longer.
public struct SilenceCheck: Sendable {
    public static let atStart: TimeInterval = 1.5
    public static let later: TimeInterval = 30
    private var since: TimeInterval?
    private var heard = false

    public init() {}

    /// Nothing arrived for a while. That time does not count as silence.
    public mutating func pause() { since = nil }

    /// How long there were only zeros.
    public func length(at now: TimeInterval) -> TimeInterval { since.map { now - $0 } ?? 0 }

    /// Returns whether the microphone counts as silent now.
    public mutating func add(_ samples: [Float], at now: TimeInterval) -> Bool {
        if samples.contains(where: { $0 != 0 }) {
            heard = true
            since = nil
            return false
        }
        if since == nil { since = now }
        return now - since! > (heard ? Self.later : Self.atStart)
    }
}
