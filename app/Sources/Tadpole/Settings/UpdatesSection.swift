import SwiftUI

struct UpdatesSection: View {
    @ObservedObject var updates: Updates

    var body: some View {
        if let status = UpdateStatus(updates.state, isWaiting: updates.isWaiting) {
            Section("Updates") {
                HStack(spacing: 10) {
                    if status.isBusy { ProgressView().controlSize(.small).accessibilityHidden(true) }
                    VStack(alignment: .leading, spacing: 4) {
                        if status.isProblem { Problem(status.text) } else { Text(status.text).monospacedDigit() }
                        if let detail = status.detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
                        if let progress = status.progress { ProgressView(value: progress).accessibilityLabel("Download of the update") }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if status.isProblem, let page = updates.releasePage { Link("Release page", destination: page) }
                    if let title = status.checkTitle { Button(title) { updates.check() } }
                    if let version = status.version {
                        Button("Skip this version") { updates.skip(version) }
                        Button("Install") { updates.install() }.buttonStyle(.borderedProminent)
                    }
                }
                if case .available(_, let notes) = updates.state, !notes.isEmpty {
                    DisclosureGroup("What's new") {
                        Text(notes).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                    }
                }
                Toggle("Check for updates every day", isOn: $updates.checksDaily)
            }
        }
    }
}

struct AboutSection: View {
    let version: String
    /// Only there in a packaged app.
    var notices = Bundle.main.url(forResource: "Notices", withExtension: "txt")
    static let source = URL(string: "https://github.com/sw-aka/tadpole")!

    var body: some View {
        Section("About") {
            LabeledContent("Version") { Text(version).textSelection(.enabled) }
            LabeledContent("License") { Text("Free software under the AGPL-3.0") }
            HStack(spacing: 16) {
                Link("Source code", destination: Self.source)
                if let notices { Button("Third-party notices") { NSWorkspace.shared.open(notices) }.buttonStyle(.link) }
            }
        }
    }
}
