import AppKit
import Combine
import TadpoleCore

/// Menu bar item, window and box. The Dock icon is only there while the window is open.
@MainActor
final class AppController: NSObject, NSMenuDelegate, NSWindowDelegate, NSMenuItemValidation {
    private let model: AppModel
    private let box: BoxPanel
    private var window: NSWindow?
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var icon: MenuIcon?
    private var bag = Set<AnyCancellable>()

    init(model: AppModel) {
        self.model = model
        let center = model.center
        box = BoxPanel(box: center.box, settings: model.settings, onCopy: center.copyText) { center.cancel() }
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        center.box.$mode.sink { [box] in box.update($0) }.store(in: &bag)
        model.settings.$corner.dropFirst().receive(on: RunLoop.main).sink { [box] _ in box.place() }.store(in: &bag)
        if let button = item.button {
            icon = MenuIcon(button: button, voice: center.box.voice) { [hotKeys = model.hotKeys, settings = model.settings] in
                MenuIconState(isRecording: center.isRecording, isProcessing: center.isProcessing,
                              isFinishing: center.box.face(showsWords: settings.showsWords)?.status == BoxFace.finishing, hasProblem: hotKeys.problem != nil)
            }
        }
        // The values are read later, all at once: stopping changes two of them.
        Publishers.Merge4(center.$isRecording.map { _ in }, center.$isProcessing.map { _ in }, center.box.$isFinishing.map { _ in }, model.hotKeys.$problem.map { _ in })
            .receive(on: DispatchQueue.main).sink { [weak self] in MainActor.assumeIsolated { self?.icon?.update() } }.store(in: &bag)
    }

    // MARK: Window

    /// The window is built on first use, so a start at login does not pay for it.
    func showWindow(_ page: AppModel.Page? = nil) {
        if let page { model.page = page }
        let window = window ?? makeWindow()
        self.window = window
        model.windowOpens()
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        model.windowCloses()
        NSApp.setActivationPolicy(.accessory)
    }

    private func makeWindow() -> NSWindow {
        let (window, sidebar) = MainWindow.make(model)
        window.center()
        window.setFrameAutosaveName("Tadpole window")
        window.delegate = self
        // The guided setup has the window for itself. Settings and history are still in the menus.
        model.$page.combineLatest(model.guided.$hasFinished).receive(on: RunLoop.main).sink { [weak window, weak sidebar] page, hasFinished in
            let isGuided = page == .setup && !hasFinished
            window?.title = isGuided ? "Set up Tadpole" : page.title
            sidebar?.isCollapsed = isGuided
        }.store(in: &bag)
        return window
    }

    // MARK: Menu bar

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Nobody looks at the permissions while the window is closed, and opening the menu does not activate the app.
        model.permissions.refresh()
        menu.removeAllItems()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector?, key: String = "", enabled: Bool = true) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            item.isEnabled = enabled && action != nil
        }
        for problem in [model.hotKeys.problem, model.center.problem].compactMap({ $0 }) {
            // Long menu titles do not wrap, so this one gets a line per sentence.
            for line in problem.components(separatedBy: ". ") { add(line.trimmingCharacters(in: CharacterSet(charactersIn: ".")), nil) }
            menu.addItem(.separator())
        }
        let center = model.center
        let shortcut = model.usesDictationKey ? "Dictation key" : KeyNames.name(model.settings.hotKey)
        if center.isRecording {
            add("Stop and transcribe (\(shortcut))", #selector(toggle))
            add("Cancel recording (Escape)", #selector(cancel))
        } else {
            add("Start dictation (\(shortcut))", #selector(toggle))
        }
        add("Copy last text", #selector(copyLast), enabled: center.lastText != nil)
        menu.addItem(.separator())
        let notes = MenuNote.all(needsSetup: model.needsSetup, model: model.engines.models.status, update: model.updates.state)
        for note in notes {
            add(note.title, #selector(showNote))
            menu.items.last?.representedObject = note.page
        }
        if !notes.isEmpty { menu.addItem(.separator()) }
        add("History", #selector(showHistory))
        add("Transcription", #selector(showTranscription))
        add("Settings\u{2026}", #selector(showSettings), key: ",")
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit Tadpole", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
    }

    @objc private func toggle() { model.toggle() }
    @objc private func cancel() { model.center.cancel() }
    @objc private func copyLast() {
        SystemClipboard.shared.write(model.center.lastText ?? "")
    }
    @objc func showHistory() { showWindow(.history) }
    @objc func showSettings() { showWindow(.settings) }
    @objc func showTranscription() { showWindow(.transcription) }
    @objc private func showNote(_ item: NSMenuItem) { showWindow(item.representedObject as? AppModel.Page) }

    @objc private func find() {
        showWindow(.history)
        model.history.wantsSearch = true
    }
    /// Without a recording there is no search field, and the guided setup is not left by accident.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(find): return model.canSearch
        case #selector(showHistory), #selector(showTranscription): return model.guided.hasFinished || model.page != .setup
        case #selector(copySelection): return copyCommand.isPossible(NSApp.keyWindow?.firstResponder)
        default: return true
        }
    }

    @objc private func copySelection() { copyCommand.perform(NSApp.keyWindow?.firstResponder) }
    private var copyCommand: CopyCommand {
        CopyCommand(recording: { [model, window] in window?.isKeyWindow == true && model.page == .history ? model.history.selected?.text : nil }, clipboard: .shared)
    }

    @objc private func showHelp() { NSWorkspace.shared.open(AboutSection.source.appendingPathComponent("blob/main/README.md")) }

    /// A program without a storyboard has to build its own menus. Without them, Cmd-V would not work.
    func installMainMenu() {
        let main = Self.mainMenu(self)
        NSApp.windowsMenu = main.item(withTitle: "Window")?.submenu
        NSApp.helpMenu = main.item(withTitle: "Help")?.submenu
        NSApp.mainMenu = main
    }

    static func mainMenu(_ controller: AnyObject?) -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""), menu = NSMenu(title: title)
            item.submenu = menu
            main.addItem(item)
            return menu
        }
        let app = submenu("Tadpole")
        app.addItem(withTitle: "About Tadpole", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Settings\u{2026}", action: #selector(showSettings), keyEquivalent: ",").target = controller
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Tadpole", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Tadpole", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = submenu("Edit")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            if title == "Copy" { edit.addItem(withTitle: title, action: #selector(copySelection), keyEquivalent: key).target = controller; continue }
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        edit.addItem(.separator())
        edit.addItem(withTitle: "Find in History", action: #selector(find), keyEquivalent: "f").target = controller
        // macOS adds the full screen command to a menu with this name.
        let view = submenu("View")
        view.addItem(withTitle: "History", action: #selector(showHistory), keyEquivalent: "1").target = controller
        view.addItem(withTitle: "Transcription", action: #selector(showTranscription), keyEquivalent: "2").target = controller
        let windowMenu = submenu("Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let help = submenu("Help")
        help.addItem(withTitle: "Tadpole Help", action: #selector(showHelp), keyEquivalent: "?").target = controller
        return main
    }
}
