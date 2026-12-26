import SwiftUI

/// Paste a share code and connect. The code is a password, so it is not readable.
struct ServerCodeForm: View {
    @ObservedObject var entry: CodeEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // First what to do, then the field for it.
            Footnote("On the other Mac, open Tadpole, go to Transcription, click \u{201C}Share this Mac\u{201D} and turn on \u{201C}Let my other devices use this Mac\u{201D}. Copy the code there and paste it here.")
            HStack(spacing: 8) {
                SecureField("Share code", text: $entry.code, prompt: Text("Paste the share code")).labelsHidden()
                    .textFieldStyle(.roundedBorder).onSubmit(submit).disabled(entry.isConnecting)
                if entry.isConnecting { ProgressView().controlSize(.small).accessibilityLabel("Connecting") }
                Button("Connect", action: submit).disabled(!entry.canConnect)
            }
            if let problem = entry.problem { Problem(problem) }
        }
    }

    private func submit() { Task { await entry.submit() } }
}
