import AppKit
import SwiftUI
import TadpoleCore

enum MainWindow {
    /// The smallest size holds every page without cutting text off.
    static let minimum = NSSize(width: 800, height: 580)

    /// Not shown yet, and without a saved position.
    @MainActor
    static func make(_ model: AppModel, _ type: NSWindow.Type = NSWindow.self) -> (NSWindow, sidebar: NSSplitViewItem) {
        let size = NSSize(width: 900, height: 660)
        let window = type.init(contentRect: NSRect(origin: .zero, size: size),
                               styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Tadpole"
        window.isReleasedWhenClosed = false
        // A window made in code does not do this by itself. Tab would not leave the sidebar.
        window.autorecalculatesKeyViewLoop = true
        let split = NSSplitViewController()
        let sidebar = NSHostingController(rootView: Sidebar(model: model))
        sidebar.sizingOptions = []
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 160
        sidebarItem.maximumThickness = 220
        sidebarItem.canCollapse = false
        sidebarItem.allowsFullHeightLayout = false
        let detail = NSHostingController(rootView: Detail(model: model))
        detail.sizingOptions = []
        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = 620
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(detailItem)
        window.contentViewController = split
        window.contentMinSize = minimum
        window.setContentSize(size)
        split.view.layoutSubtreeIfNeeded()
        split.splitView.setPosition(170, ofDividerAt: 0)
        return (window, sidebarItem)
    }
}

struct Sidebar: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var permissions: Permissions
    @ObservedObject private var engines: Engines
    @ObservedObject private var guided: GuidedSetup
    init(model: AppModel) {
        self.model = model
        permissions = model.permissions
        engines = model.engines
        guided = model.guided
    }

    var body: some View {
        List(selection: Binding(get: { model.page }, set: { if let page = $0 { model.page = page } })) {
            entry("clock", .history)
            entry("waveform", .transcription)
            entry("gearshape", .settings)
            // Stays while it is open, so that the page does not vanish with its last step.
            if model.hasOpenSteps || model.page == .setup {
                entry(model.needsSetup ? "exclamationmark.circle" : "checklist", .setup)
            }
        }
        .listStyle(.sidebar)
        .background(ListFocus())
    }

    /// macOS 27 shows the selected entry in bold, but often leaves the old one bold.
    /// Only a weight on the text itself helps, not one on the label.
    private func entry(_ symbol: String, _ page: AppModel.Page) -> some View {
        Label { Text(page.title).fontWeight(model.page == page ? .bold : .regular) } icon: { Image(systemName: symbol) }.tag(page)
    }
}

struct Detail: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var hotKeys: HotKeys
    @ObservedObject private var center: DictationCenter
    @ObservedObject private var guided: GuidedSetup
    /// The shortcut warning that the user has read.
    @AppStorage("seenClash") private var seenClash = ""
    init(model: AppModel) { self.model = model; hotKeys = model.hotKeys; center = model.center; guided = model.guided }

    var body: some View {
        VStack(spacing: 0) {
            if model.page == .history {
                ForEach([hotKeys.problem, center.problem].compactMap { $0 }, id: \.self) { text in
                    Problem(text).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 8)
                        .background(.orange.opacity(0.1))
                    Divider()
                }
                // Both can live with it, so once is enough.
                if let clash = hotKeys.clash, clash != seenClash {
                    HStack(alignment: .firstTextBaseline) {
                        Problem(clash).frame(maxWidth: .infinity, alignment: .leading)
                        Button("OK") { seenClash = clash }.accessibilityHint("Hides this message")
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8).background(.orange.opacity(0.1))
                    Divider()
                }
            }
            switch model.page {
            case .history: HistoryView(model: model, history: model.history, center: model.center, settings: model.settings)
            case .transcription: TranscriptionView(model: model)
            case .settings: SettingsView(model: model)
            case .setup: if guided.hasFinished { ChecklistView(model: model) } else { GuidedSetupView(model: model) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
