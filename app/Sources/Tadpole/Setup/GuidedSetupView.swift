import SwiftUI
import TadpoleCore

/// The first start: how to transcribe, permissions, shortcut, try it.
struct GuidedSetupView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var guided: GuidedSetup
    init(model: AppModel) { self.model = model; guided = model.guided }

    var body: some View {
        VStack(spacing: 0) {
            StepBar(model: model).padding(.vertical, 14)
            Divider()
            ScrollView {
                Group {
                    switch guided.step {
                    case .speech: SpeechStep(model: model)
                    case .permissions: PermissionStep(model: model)
                    case .shortcut: ShortcutStep(model: model)
                    case .tryIt: TryStep(model: model)
                    }
                }
                .frame(maxWidth: 660).padding(.horizontal, 32).padding(.vertical, 24)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            // A new step starts at its top.
            .id(guided.step)
            Divider()
            SetupFooter(model: model).padding(.horizontal, 20).padding(.vertical, 14)
        }
    }
}

struct StepHeading: View {
    let title: String
    let text: String
    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.title.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct StepBar: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var guided: GuidedSetup
    @ObservedObject private var engines: Engines
    @ObservedObject private var models: ModelStore
    @ObservedObject private var permissions: Permissions
    @ObservedObject private var hotKeys: HotKeys
    init(model: AppModel) {
        self.model = model
        guided = model.guided
        engines = model.engines
        models = model.engines.models
        permissions = model.permissions
        hotKeys = model.hotKeys
    }

    private var current: GuidedSetup.Step { guided.step }

    var body: some View {
        HStack(spacing: 10) {
            ForEach(GuidedSetup.Step.allCases, id: \.self) { step in
                if step != .speech { Capsule().fill(.quaternary).frame(width: 28, height: 2) }
                HStack(spacing: 6) {
                    marker(step)
                    Text(step.title).fontWeight(step == current ? .semibold : .regular).foregroundStyle(step == current ? .primary : .secondary)
                }
            }
        }
        .font(.callout)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(current.spoken)
    }

    @ViewBuilder private func marker(_ step: GuidedSetup.Step) -> some View {
        let isDone = step.rawValue < current.rawValue && (step == .speech ? engines.speech == .ready : model.hasDone(step))
        Image(systemName: isDone ? "checkmark.circle.fill" : "\(step.rawValue + 1).circle\(step == current ? ".fill" : "")")
            .imageScale(.large).symbolRenderingMode(step == current || isDone ? .palette : .monochrome)
            .foregroundStyle(step == current || isDone ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary), step == current ? AnyShapeStyle(.tint) : AnyShapeStyle(Color(nsColor: .systemGray)))
    }
}

/// Back, the download that goes on in the background, and Continue.
private struct SetupFooter: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var guided: GuidedSetup
    @ObservedObject private var engines: Engines
    @ObservedObject private var models: ModelStore
    @ObservedObject private var permissions: Permissions
    @ObservedObject private var hotKeys: HotKeys
    init(model: AppModel) {
        self.model = model
        guided = model.guided
        engines = model.engines
        models = model.engines.models
        permissions = model.permissions
        hotKeys = model.hotKeys
    }

    var body: some View {
        ZStack {
            // In the middle of the window, however wide the buttons are.
            if guided.step != .speech { DownloadNote(models: models) }
            HStack(spacing: 16) {
                if guided.step != .speech { Button("Back") { guided.back() } }
                Spacer(minLength: 0)
                next
            }
        }
        .controlSize(.large)
        .frame(minHeight: 32)
    }

    /// Blue only if nothing on the page is more important.
    @ViewBuilder private var next: some View {
        switch guided.step {
        case .tryIt:
            if permissions.microphone == .granted, model.speechIsOnItsWay {
                Button("Done") { model.finishSetup() }.buttonStyle(.borderedProminent)
            } else {
                Button("Finish later") { model.finishSetup() }
            }
        case .speech where model.hasDone(.speech) && !model.speechIsOnItsWay:
            Button("Continue") { guided.next() }
        default:
            if model.hasDone(guided.step) {
                Button("Continue") { guided.next() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            } else {
                Button("Skip for now") { guided.next() }
            }
        }
    }
}

private struct DownloadNote: View {
    @ObservedObject var models: ModelStore

    var body: some View {
        let status = models.status
        if let short = status.short {
            VStack(spacing: 6) {
                row(status, short)
                if [.resume, .retry].contains(status.action) { LicenseLine(model: models.model) }
            }
            .help(status.text)
        }
    }

    private func row(_ status: ModelStatus, _ short: String) -> some View {
        HStack(spacing: 10) {
            if status.isProblem { Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).accessibilityHidden(true) }
            Text(short).font(.callout).foregroundStyle(.secondary).monospacedDigit()
            if !status.isProblem { DownloadBar(status: status).frame(width: 110) }
            if let action = status.action, action != .pause { ModelButton(models: models, action: action).controlSize(.regular) }
        }
    }
}
