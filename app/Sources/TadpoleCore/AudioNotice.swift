import Foundation

/// Trouble with the microphone, as a whole sentence and as a short note for the box.
public enum AudioNotice: Equatable, Sendable {
    case silent
    case hung
    case missing
    case cannotOpen(String)
    case fallback(using: String)
    case lidClosed(using: String)
    case switched(from: String, to: String)

    public var message: String {
        switch self {
        case .silent: return "The microphone is silent. It may be muted, or the lid may be closed."
        case .hung: return "The microphone does not respond. Stop, then try again or choose another one in Settings."
        case .missing: return "No microphone found. Connect one to go on."
        case .cannotOpen(let name): return "\(name) could not be opened. Trying again."
        case .fallback(let name): return "The chosen microphone is not connected. Using \(name)."
        case .lidClosed(let name): return "The lid is closed, so the microphone of this Mac is off. Using \(name)."
        case .switched(let old, let new): return "\(old) stopped. Using \(new)."
        }
    }

    public var note: String {
        switch self {
        case .silent: return "No sound, is it muted?"
        case .hung: return "Microphone does not respond"
        case .missing: return "No microphone, connect one"
        case .cannotOpen: return "Cannot open the microphone"
        case .fallback(let name), .lidClosed(let name), .switched(_, let name): return "Using \(name)"
        }
    }
}
