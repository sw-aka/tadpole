import SwiftUI
import TadpoleCore

/// Where speech becomes text: this Mac, another one, and who else may use this one.
struct TranscriptionView: View {
    let model: AppModel
    @ObservedObject private var engines: Engines
    @ObservedObject private var models: ModelStore
    init(model: AppModel) { self.model = model; engines = model.engines; models = model.engines.models }

    var body: some View {
        Form {
            if let server = engines.server, models.state == .ready {
                PlaceSection(engines: engines, server: server)
            } else if engines.server == nil, models.state == .missing {
                Section {
                    InfoRow(symbol: "waveform.slash", title: "Nothing turns speech into text yet",
                            detail: "Recordings are saved, and you can transcribe them later in History. Download the speech model or connect another Mac.") {}
                }
            }
            ThisMacSection(engines: engines, models: models, unload: model.unloadMinutes)
            SecondMacSection(engines: engines, models: models, entry: model.codeEntry, copy: model.clipboard.writeConcealed, announce: model.announce)
        }
        .formStyle(.grouped)
        .task { if engines.server != nil { await engines.checkServer() } }
    }
}

/// Only when there is a choice.
private struct PlaceSection: View {
    @ObservedObject var engines: Engines
    let server: RemoteServer

    var body: some View {
        Section {
            Picker("Transcribe on", selection: Binding(get: { engines.preferred ?? .thisMac }, set: engines.prefer)) {
                Text("This Mac").tag(Engines.Place.thisMac)
                Text(server.name).tag(Engines.Place.server)
            }
            .pickerStyle(.radioGroup)
        } footer: {
            Footnote(engines.preferred == .server ? "If \(server.name) cannot be reached, this Mac steps in."
                : "Your voice stays on this Mac. If you choose \(server.name), this Mac steps in when it cannot be reached.")
        }
    }
}

private struct ThisMacSection: View {
    @ObservedObject var engines: Engines
    @ObservedObject var models: ModelStore
    @ObservedObject var unload: NumberEditor
    /// Minutes. Four numbers in a row would look like an IP address to the checks of the source.
    private static let choices = [5, 15, 30] + [60]
    @State private var asksToDelete = false
    @State private var isDeleting = false
    @State private var problem: String?

    private var status: ModelStatus { models.status }
    private var hasPart: Bool { status.fraction != nil && status.action != .pause }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                InfoRow(symbol: "laptopcomputer", title: "Speech model", detail: "\(models.model.title). \(detail)") {
                    if hasPart { Button("Discard", role: .destructive) { models.discard() }.help("Delete the part that is already here") }
                    if let action = status.action { ModelButton(models: models, action: action) }
                }
                DownloadBar(status: status)
                if status.isProblem { Problem(status.text) }
                if [.download, .resume, .retry].contains(status.action) { LicenseLine(model: models.model) }
            }
            if case .failed(let message) = engines.local { Problem(message) }
            if models.state == .ready {
                Picker("Free up memory", selection: Binding(get: { engines.unloadMinutes }, set: { unload.text = "\($0)"; unload.commit() })) {
                    ForEach(Set(Self.choices + [engines.unloadMinutes]).subtracting([0]).sorted(), id: \.self) {
                        Text("After \($0) \($0 == 1 ? "minute" : "minutes") without dictation").tag($0)
                    }
                    Text("Never").tag(0)
                }
                if let problem = unload.problem { Problem(problem) }
                // Last, because hardly anybody comes here for it.
                LabeledContent("Uses \(ModelStatus.megabytes(models.model.size)) of storage") {
                    if isDeleting { ProgressView().controlSize(.small).accessibilityLabel("Deleting") }
                    Button("Delete speech model") { asksToDelete = true }.disabled(isDeleting)
                        .confirmationDialog("Delete the speech model?", isPresented: $asksToDelete) {
                            Button("Delete", role: .destructive, action: delete)
                        } message: {
                            Text(Consequence.deletingModel(size: models.model.size, server: engines.server?.name, isSharing: engines.sharing != .off))
                        }
                }
            }
            if let problem { Problem(problem) }
        } header: { Text("This Mac") } footer: {
            if models.state == .ready { Footnote("The speech model needs memory while it is ready. Once that is free again, you can still talk at once, but the first words appear a little later.") }
        }
    }

    private var detail: String {
        let size = ModelStatus.megabytes(models.model.size)
        switch models.state {
        case .missing: return "\(size) to download"
        case .ready:
            switch engines.local {
            case .starting: return "Starting"
            case .failed: return "Not running"
            case .off, .running: return "Ready"
            }
        case .failed(_, let received): return received > 0 ? "Stopped at \(received / 1_000_000) of \(size)" : "Not downloaded, \(size)"
        default: return status.text
        }
    }

    private func delete() {
        isDeleting = true
        problem = nil
        Task {
            do { try await engines.deleteModel() } catch { problem = Failure(error).message }
            isDeleting = false
        }
    }
}

/// Most people have one Mac, so this is folded away until it is used.
private struct SecondMacSection: View {
    @ObservedObject var engines: Engines
    @ObservedObject var models: ModelStore
    let entry: CodeEntry
    let copy: (String) -> Void
    let announce: (String) -> Void
    @State private var opensSharing = false

    private var showsSharing: Bool { opensSharing || engines.sharing != .off }

    var body: some View {
        Section {
            ServerRows(engines: engines, models: models, entry: entry)
            SharingRows(engines: engines, models: models, isOpen: $opensSharing, copy: copy, announce: announce)
        } header: { Text("Second Mac") } footer: {
            Footnote(engines.sharing != .off ? "The share code is like a password, so keep it to your own devices. Tadpole has to be running here. macOS may ask to allow incoming connections."
                : showsSharing ? "Other devices can send recordings here and get the text back. Everything is encrypted."
                : "If you have two Macs, one can transcribe for the other.")
        }
    }
}

private struct ServerRows: View {
    @ObservedObject var engines: Engines
    @ObservedObject var models: ModelStore
    @ObservedObject var entry: CodeEntry
    /// Nil until the user opens or closes it.
    @State private var isOpened: Bool?
    @State private var asksToRemove = false
    @State private var problem: String?

    var body: some View {
        if let server = engines.server {
            InfoRow(symbol: "desktopcomputer", title: server.name, detail: state) {
                if engines.serverState == .checking { ProgressView().controlSize(.small).accessibilityHidden(true) }
                Button("Test") { Task { await engines.checkServer() } }.disabled(engines.serverState == .checking)
                    .accessibilityLabel("Test the connection to \(server.name)")
                Button("Remove") { asksToRemove = true }.accessibilityLabel("Remove \(server.name)")
                    .confirmationDialog("Remove \(server.name)?", isPresented: $asksToRemove) {
                        Button("Remove", role: .destructive, action: remove)
                    } message: { Text(Consequence.removingServer(hasModel: models.state == .ready)) }
            }
            if case .failed(let failure) = engines.serverState { Problem(failure.message) }
            if let problem { Problem(problem) }
        } else {
            // Without a model, this is one of the two ways to go on.
            let isOpen = entry.isInUse || isOpened ?? (models.state == .missing)
            FoldRow(title: "Use another Mac", state: "Not connected", isOpen: isOpen, isLocked: entry.isInUse) { isOpened = !isOpen }
            if isOpen { ServerCodeForm(entry: entry).padding(.vertical, 2) }
        }
    }

    private var state: String {
        switch engines.serverState {
        case .unknown: return "Not tested yet"
        case .checking: return "Connecting"
        case .connected: return "Connected"
        case .failed: return "Not connected"
        }
    }

    private func remove() {
        problem = nil
        Task { do { try await engines.removeServer() } catch { problem = Failure(error).message } }
    }
}
