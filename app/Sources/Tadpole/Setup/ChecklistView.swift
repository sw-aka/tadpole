import SwiftUI
import TadpoleCore

/// After the guided setup: what is still open, or open again.
struct ChecklistView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var engines: Engines
    @ObservedObject private var models: ModelStore
    @ObservedObject private var permissions: Permissions
    init(model: AppModel) { self.model = model; engines = model.engines; models = model.engines.models; permissions = model.permissions }

    var body: some View {
        Form {
            Section {
                Step(title: "Speech to text", detail: speech, isDone: engines.speech == .ready) {
                    Button("Open Transcription") { model.page = .transcription }
                }
                PermissionRows(permissions: permissions)
            } footer: { Footnote(model.hasOpenSteps ? "This page goes away when everything is done." : "All done. This page goes away when you leave it.") }
        }
        .formStyle(.grouped)
    }

    private var speech: String {
        switch (engines.preferred, engines.speech) {
        case (.server, _): return "On \(engines.server?.name ?? "another Mac")."
        case (_, .ready): return "On this Mac."
        default: return models.status.short.map { $0 + "." } ?? "Needs the speech model on this Mac, or another Mac that has it. Until then, recordings are only saved."
        }
    }
}
