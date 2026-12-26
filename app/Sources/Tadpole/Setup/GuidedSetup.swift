import Combine
import Foundation

/// Where the user is in the guided setup. Every step is stored, so quitting in the middle loses nothing.
@MainActor
final class GuidedSetup: ObservableObject {
    enum Step: Int, CaseIterable {
        case speech, permissions, shortcut, tryIt
        var title: String {
            switch self {
            case .speech: return "Speech"
            case .permissions: return "Permissions"
            case .shortcut: return "Shortcut"
            case .tryIt: return "Try it"
            }
        }
        /// For VoiceOver.
        var spoken: String { "Step \(rawValue + 1) of \(Self.allCases.count), \(title)" }
    }

    @Published private(set) var step: Step { didSet { defaults.set(step.rawValue, forKey: "setupStep") } }
    @Published private(set) var hasFinished: Bool { didSet { defaults.set(hasFinished, forKey: "hasFinishedSetup") } }
    /// The second way, a server, is open in the first step.
    @Published var showsServer = false

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        step = Step(rawValue: defaults.integer(forKey: "setupStep")) ?? .speech
        hasFinished = defaults.bool(forKey: "hasFinishedSetup")
    }

    func back() { move(-1) }
    func next() { move(1) }
    func open(_ new: Step) { if step != new { step = new } }
    func finish() { hasFinished = true }

    private func move(_ by: Int) { if let new = Step(rawValue: step.rawValue + by) { step = new } }
}
