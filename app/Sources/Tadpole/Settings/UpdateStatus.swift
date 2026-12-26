import Foundation

/// The state of the updates in words. `nil` for a copy of the app that cannot update itself.
struct UpdateStatus: Equatable {
    var text: String
    var detail: String?
    var progress: Double?
    var isBusy = false
    var isProblem = false
    /// Only with a version to install.
    var version: String?
    var checkTitle: String?

    init?(_ state: Updates.State, isWaiting: Bool = false, now: Date = Date()) {
        switch state {
        case .unavailable: return nil
        case .idle(nil):
            text = "Not checked yet"
            checkTitle = "Check now"
        case .idle(let date?):
            text = "Tadpole is up to date"
            // The clock may be a little ahead of `now`, and "in 0 seconds" would be odd.
            detail = "Checked " + (now.timeIntervalSince(date) < 60 ? "just now" : date.formatted(.relative(presentation: .named)))
            checkTitle = "Check now"
        case .checking:
            text = "Checking for a new version"
            isBusy = true
        case .available(let version, _):
            text = "Tadpole \(version) is available"
            detail = "Tadpole closes and opens again to install it."
            self.version = version
        case .downloading(let version, let progress):
            text = "Downloading Tadpole \(version), \(Int(progress * 100))%"
            self.progress = progress
        case .installing(let version):
            text = "Installing Tadpole \(version)"
            detail = isWaiting ? "Waits until all dictations are done, also those of other devices that use this Mac, and open questions are answered." : "Tadpole opens again by itself."
            isBusy = true
        case .failed(let message):
            text = message
            isProblem = true
            checkTitle = "Try again"
        }
    }
}
