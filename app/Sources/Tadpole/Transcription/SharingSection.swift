import SwiftUI
import TadpoleCore

/// Lets other devices use the model of this Mac.
struct SharingRows: View {
    @ObservedObject var engines: Engines
    @ObservedObject var models: ModelStore
    /// By the user. It is open anyway while it is on.
    @Binding var isOpen: Bool
    let copy: (String) -> Void
    var announce: (String) -> Void = { _ in }
    @State private var isBusy = false

    private var isOn: Bool { engines.sharing != .off }

    var body: some View {
        FoldRow(title: "Share this Mac", state: isOn ? "On" : "Off", isOpen: isOpen, isLocked: isOn) { isOpen.toggle() }
        if isOn || isOpen {
            Toggle(isOn: Binding(get: { isOn }, set: { on in change { await engines.setSharing(on) } })) {
                Text("Let my other devices use this Mac")
                if models.state != .ready { Text("Needs the speech model on this Mac.") }
            }
            // It can always be turned off.
            .disabled(isBusy || (models.state != .ready && !isOn))
            if isOn {
                Toggle(isOn: Binding(get: { engines.sharesOnLocalNetwork }, set: { on in change { await engines.setSharesOnLocalNetwork(on) } })) {
                    Text("Also allow on my local network")
                    Text("For devices on the same Wi-Fi or cable, without Tailscale or Meshnet. It counts for every network you join, also in a cafe.")
                }
                .disabled(isBusy)
                state
            }
            // Also without a working address, so a lost device can be locked out at any time.
            if engines.hasShareCode { ShareCodeRow(code: engines.shareCode, engines: engines, copy: copy, announce: announce) }
        }
    }

    @ViewBuilder private var state: some View {
        switch engines.sharing {
        case .off: EmptyView()
        case .starting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Starting").foregroundStyle(.secondary)
            }
        case .failed(let message): Problem(message)
        case .on(let addresses) where addresses.isEmpty:
            InfoRow(symbol: "network.slash", title: "Not reachable yet",
                    detail: "For devices at home, turn on the local network above. For devices anywhere else, set up Tailscale or Meshnet on both. Sharing then starts by itself.") {}
        case .on(let addresses):
            ForEach(addresses) { AddressRow(address: $0) }
        }
    }

    private func change(_ work: @escaping () async -> Void) {
        isBusy = true
        // Turned off, it stays open under the pointer.
        isOpen = true
        Task { await work(); isBusy = false }
    }
}

private struct AddressRow: View {
    let address: Engines.SharedAddress
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent {
                Text(address.address).textSelection(.enabled).monospacedDigit()
            } label: {
                Label { Text(address.network.rawValue) } icon: {
                    if address.isStarting { ProgressView().controlSize(.small).accessibilityHidden(true) }
                    else if address.problem == nil { DoneMark().accessibilityLabel("Works") }
                    else { Image(systemName: "xmark.circle.fill").foregroundStyle(.orange).accessibilityLabel("Does not work") }
                }
            }
            if let note = address.isStarting ? "Starting" : address.problem { Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.leading, 28) }
        }
        .accessibilityElement(children: .combine)
    }
}

struct ShareCodeRow: View {
    /// nil while no other device could use it.
    let code: String?
    let engines: Engines
    let copy: (String) -> Void
    var announce: (String) -> Void = { _ in }
    @State var isShown = false
    @State private var isCopied = false
    @State private var asksForNew = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent {
                if let code {
                    Button(isShown ? "Hide" : "Show") { isShown.toggle() }.accessibilityLabel(isShown ? "Hide the share code" : "Show the share code")
                    Button(isCopied ? "Copied" : "Copy") { copyCode(code) }.accessibilityLabel(isCopied ? "Copied" : "Copy the share code")
                }
                Button("New code") { asksForNew = true }
                    .confirmationDialog("Make a new code?", isPresented: $asksForNew) {
                        Button("Make new code", role: .destructive, action: renew)
                    } message: { Text("The old code stops working. Every device that uses this Mac has to be connected again with the new one.") }
            } label: {
                Text("Share code")
                if code == nil { Text("Shown here when other devices can reach this Mac. Make a new code to lock out a lost device now.") }
            }
            if isShown, let code {
                Text(Self.lines(code)).font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10).background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }
            if let problem { Problem(problem) }
        }
        // Hidden again when it comes back.
        .onChange(of: code == nil) { _, isGone in if isGone { isShown = false } }
    }

    /// Text that wraps by itself gets hyphens that are not in the code. Line breaks do not matter in one.
    static func lines(_ code: String) -> String {
        stride(from: 0, to: code.count, by: 64).map { String(code.dropFirst($0).prefix(64)) }.joined(separator: "\n")
    }

    private func copyCode(_ code: String) {
        copy(code)
        isCopied = true
        announce("Copied")
        Task { try? await Task.sleep(for: .seconds(1.5)); isCopied = false }
    }

    /// Returns what went wrong. Says the result, because a new code looks like the old one, and is hidden.
    static func renew(_ engines: Engines, _ announce: (String) -> Void) async -> String? {
        do { try await engines.renewShareCode() } catch {
            let problem = Failure(error).message
            announce(problem)
            return problem
        }
        announce("There is a new code. The old one no longer works.")
        return nil
    }

    private func renew() {
        problem = nil
        Task { problem = await Self.renew(engines, announce) }
    }
}
