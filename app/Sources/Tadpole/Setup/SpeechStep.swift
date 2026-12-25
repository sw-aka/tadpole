import SwiftUI
import TadpoleCore

/// This Mac is the way for nearly everybody. A server is there for those who know what it is.
struct SpeechStep: View {
    let model: AppModel
    @ObservedObject private var guided: GuidedSetup
    @ObservedObject private var engines: Engines
    @ObservedObject private var models: ModelStore
    init(model: AppModel) { self.model = model; guided = model.guided; engines = model.engines; models = model.engines.models }

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56).accessibilityHidden(true)
                StepHeading(title: "Welcome to Tadpole", text: "Press a shortcut, talk, and your words appear where you type.")
            }
            // The one that is in use comes first.
            if engines.server == nil { thisMac; server } else { server; thisMac }
        }
    }

    private var thisMac: some View {
        let status = models.status
        return HStack(alignment: .top, spacing: 16) {
            Image(systemName: "laptopcomputer").font(.system(size: 34, weight: .light)).foregroundStyle(.tint).frame(width: 48).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(engines.server != nil ? "Also on this Mac (optional)" : models.state == .missing ? "Download the speech model" : "Speech model").font(.title2.weight(.semibold))
                    Text(about)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if models.state == .missing {
                    VStack(alignment: .leading, spacing: 10) {
                        button("Download", isMain: engines.server == nil)
                        LicenseLine(model: models.model)
                    }
                } else {
                    progress(status)
                }
            }
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading).card()
    }

    private var about: String {
        // Nobody wants to read about a download that is done.
        let size = models.state == .ready ? nil : "\(models.model.size / 1_000_000)\u{00A0}MB"
        if let server = engines.server { return "Takes over when \(server.name) cannot be reached." + (size.map { " A download of \($0)." } ?? "") }
        return "It turns your speech into text on this Mac, so your voice never leaves it. English only. Works offline" + (size.map { " after a download of \($0)." } ?? ".")
    }

    private func progress(_ status: ModelStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if models.state == .ready {
                    DoneMark().accessibilityHidden(true)
                    Text("The speech model is ready")
                } else if status.isProblem {
                    Problem(status.text)
                } else {
                    Text(status.text).monospacedDigit()
                }
                Spacer(minLength: 12)
                if let action = status.action {
                    if action == .pause { ModelButton(models: models, action: action) }
                    else { ModelButton(models: models, action: action).buttonStyle(.borderedProminent) }
                }
            }
            .frame(minHeight: 24)
            DownloadBar(status: status)
            if status.action == .pause { Text("You can continue. The download goes on in the background.").font(.callout).foregroundStyle(.secondary) }
            if [.resume, .retry].contains(status.action) { LicenseLine(model: models.model) }
        }
        // As high as the button to download, so that what is below stays where it is.
        .frame(minHeight: models.state == .ready ? nil : 70, alignment: .top)
    }

    @ViewBuilder private func button(_ title: String, isMain: Bool) -> some View {
        let button = Button { models.download() } label: { Text(title).frame(minWidth: 120) }.controlSize(.extraLarge)
        if isMain { button.buttonStyle(.borderedProminent) } else { button }
    }

    @ViewBuilder private var server: some View {
        if let server = engines.server {
            InfoRow(title: "Connected to \(server.name)",
                    detail: "Your speech becomes text there. You can change this on the Transcription page at any time.") {}
                .padding(.horizontal, 20).padding(.vertical, 8).card()
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Button { guided.showsServer.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: guided.showsServer ? "chevron.down" : "chevron.right").imageScale(.small).frame(width: 12)
                        Text("Use another Mac that already has Tadpole")
                    }
                    .foregroundStyle(.secondary).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(guided.showsServer ? "Expanded" : "Collapsed")
                if guided.showsServer { ServerCodeForm(entry: model.codeEntry).padding(.leading, 18) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20)
        }
    }
}

struct PermissionStep: View {
    let model: AppModel
    var body: some View {
        VStack(spacing: 20) {
            StepHeading(title: "Let Tadpole listen and type", text: "macOS asks you to allow these. You can change them later in System Settings.")
            VStack(alignment: .leading, spacing: 10) { PermissionRows(permissions: model.permissions, isDivided: true) }
                .padding(20).frame(maxWidth: .infinity, alignment: .leading).card()
        }
    }
}
