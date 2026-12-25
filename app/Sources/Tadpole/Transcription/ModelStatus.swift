import Foundation
import TadpoleCore

/// The state of the speech model in words, the same on every page and in the menu.
struct ModelStatus: Equatable {
    enum Action: String { case download = "Download", pause = "Pause", resume = "Resume", retry = "Try again" }

    var text: String
    /// How much is there. `nil` where a bar says nothing.
    var fraction: Double?
    var action: Action?
    var isProblem = false
    /// Work goes on without a known end.
    var isChecking = false
    /// For the menu and the foot of the setup. Only while there is something to tell.
    var short: String?

    init(_ state: ModelStore.State, size: Int64) {
        func part(_ received: Int64, _ total: Int64) -> Double { total > 0 ? min(1, max(0, Double(received) / Double(total))) : 0 }
        func amount(_ received: Int64, _ total: Int64) -> String { "\(received / 1_000_000) of \(Self.megabytes(total))" }
        switch state {
        case .missing:
            text = "Not downloaded"
            action = .download
        case .downloading(let received, let total):
            text = "Downloading, \(amount(received, total))"
            fraction = part(received, total)
            action = .pause
            // Rounded down: 100% would look finished.
            short = "Downloading speech model, \(Int(part(received, total) * 100))%"
        case .paused(let received, let total):
            text = "Paused at \(amount(received, total))"
            fraction = part(received, total)
            action = .resume
            short = "Speech model download is paused"
        case .checking:
            text = "Checking the download"
            isChecking = true
            short = "Checking speech model"
        case .ready:
            text = "Ready"
        case .failed(let message, let received):
            text = message
            fraction = received > 0 ? part(received, size) : nil
            action = .retry
            isProblem = true
            short = "Speech model download stopped"
        }
    }

    static func megabytes(_ bytes: Int64) -> String { "\(bytes / 1_000_000) MB" }
}

extension ModelStore {
    var status: ModelStatus { ModelStatus(state, size: model.size) }

    func perform(_ action: ModelStatus.Action) { action == .pause ? pause() : download() }
}

/// What the confirmations say. They have to name what still works afterwards.
enum Consequence {
    static func deletingModel(size: Int64, server: String?, isSharing: Bool) -> String {
        var parts = ["This frees \(ModelStatus.megabytes(size))."]
        if let server {
            parts.append("Dictation keeps working with \(server), but this Mac can no longer step in when \(server) cannot be reached.")
        } else {
            parts.append("After that, Tadpole only saves your recordings. You can transcribe them in History once you download the model again or connect another Mac.")
        }
        if isSharing { parts.append("Your other devices can no longer use this Mac.") }
        return parts.joined(separator: " ")
    }

    static func removingServer(hasModel: Bool) -> String {
        hasModel ? "Dictation keeps working on this Mac. To use the other Mac again, you need its share code."
            : "After that, Tadpole only saves your recordings. You can transcribe them in History once you download the speech model or connect another Mac."
    }
}
