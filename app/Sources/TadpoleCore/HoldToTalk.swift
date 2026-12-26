import Foundation

/// Tells holding the shortcut from tapping it. It only knows the press that began a recording. If in doubt it was a tap,
/// so the recording goes on until the next press.
public struct HoldToTalk: Sendable {
    /// Shorter is a tap.
    public static let holdTime: TimeInterval = 0.6
    private var began: TimeInterval?
    /// When the key was last seen down. `nil` as long as macOS did not tell.
    private var seenDown: TimeInterval?
    private var ups = 0

    public init() {}

    public mutating func begin(at time: TimeInterval) {
        self = HoldToTalk()
        began = time
    }

    /// The recording ended in some other way, so letting go means nothing.
    public mutating func end() { self = HoldToTalk() }

    /// Whether the key is still down after the time for a tap.
    public func isHeld(at time: TimeInterval) -> Bool {
        guard let began else { return false }
        // A release that is reported late does not make a tap longer.
        return min(time, seenDown ?? time) - began >= Self.holdTime
    }

    /// Whether another look at the key can still tell something.
    public func needsLook(at time: TimeInterval) -> Bool {
        guard let began else { return false }
        return seenDown != nil || time - began < Self.holdTime
    }

    /// macOS says that the key was let go. Returns whether that ends the recording.
    public mutating func release(at time: TimeInterval) -> Bool {
        defer { end() }
        return isHeld(at: time)
    }

    /// The release can get lost, so somebody also looks at the key. Returns whether letting go ends the recording.
    public mutating func look(isDown: Bool, at time: TimeInterval) -> Bool {
        guard began != nil else { return false }
        if isDown {
            seenDown = time
            ups = 0
            return false
        }
        // Never seen down: macOS may not tell at all.
        guard seenDown != nil else { return false }
        ups += 1
        // A worn key can be up for an instant.
        return ups >= 2 && release(at: time)
    }
}
