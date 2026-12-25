import SwiftUI

struct PermissionRows: View {
    @ObservedObject var permissions: Permissions
    var isDivided = false

    var body: some View {
        Group {
            Step(title: "Microphone", detail: "Tadpole listens only while you dictate.",
                 isDone: permissions.microphone == .granted) {
                Button(permissions.microphone == .notAsked ? "Allow" : "Open System Settings") { permissions.askForMicrophone() }
            }
            // On one row, because a group gives it to each of them. macOS does not tell when the user changes something.
            .task(id: permissions.isWindowOpen) {
                while permissions.isWindowOpen, !Task.isCancelled {
                    permissions.refresh()
                    try? await Task.sleep(for: .seconds(1.5))
                }
            }
            if isDivided { Divider() }
            Step(title: PasteAccess.name(), detail: PasteAccess.steps(isSplit: PasteAccess.isSplit(), hasOnlyChosenApps: permissions.hasOnlyChosenApps,
                                                                      mayNeedRepair: permissions.mayNeedRepair),
                 isDone: permissions.accessibility == .granted) {
                VStack(alignment: .trailing) {
                    Button("Open System Settings") { permissions.askForAccessibility() }
                    if permissions.hasOnlyChosenApps { Button("Paste Anyway") { permissions.pasteAnyway() } }
                }
            }
            if isDivided { Divider() }
            Step(title: "Clipboard (optional)", detail: "Lets Tadpole put back what you had copied before. Without it, each dictation replaces that.",
                 isDone: permissions.clipboard == .granted) {
                Button(permissions.clipboard == .notAsked ? "Allow" : "Open System Settings") { permissions.askForClipboard() }
            }
            if let hint = permissions.clipboardHint { Problem(hint) }
        }
    }
}

/// One thing that is done or still open.
struct Step<Action: View>: View {
    let title: String
    let detail: String
    let isDone: Bool
    @ViewBuilder var action: Action

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group { if isDone { DoneMark() } else { Image(systemName: "circle").foregroundStyle(.secondary) } }.font(.title3).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    // Without the button there is more room, but the lines should not break anew.
                    .frame(maxWidth: 400, alignment: .leading)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title), \(isDone ? "done" : "not done")")
            .accessibilityValue(detail)
            Spacer(minLength: 12)
            if !isDone { action.accessibilityHint("For \(title)") }
        }
        .padding(.vertical, 4)
    }
}
