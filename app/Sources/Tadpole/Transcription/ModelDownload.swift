import SwiftUI
import TadpoleCore

/// The bar of a download. Nothing if there is no download.
struct DownloadBar: View {
    let status: ModelStatus

    var body: some View {
        if status.isChecking {
            ProgressView().progressViewStyle(.linear).accessibilityLabel("Checking the speech model")
        } else if let fraction = status.fraction {
            ProgressView(value: fraction).accessibilityLabel("Download of the speech model")
        }
    }
}

struct ModelButton: View {
    let models: ModelStore
    let action: ModelStatus.Action

    var body: some View {
        Button(action.rawValue) { models.perform(action) }
            .accessibilityLabel("\(action.rawValue)\(action == .retry ? " to download" : "") the speech model")
    }
}

/// Has to be next to every button that starts a download.
struct LicenseLine: View {
    let model: SpeechModel
    var body: some View {
        HStack(spacing: 4) {
            Text("By downloading, you accept the license of the speech model.").foregroundStyle(.secondary)
            Link("Read the license", destination: model.license)
        }
        .font(.caption)
    }
}
