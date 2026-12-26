import AppKit
import TadpoleCore

// New files are private, including the ones SQLite creates.
umask(0o077)
setvbuf(stdout, nil, _IOLBF, 0)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options: DeveloperOptions
    private var lock: InstanceLock?
    private var model: AppModel?
    private var controller: AppController?

    init(options: DeveloperOptions) { self.options = options }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let isLogin = event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        do {
            var testAudio: URL?
            if case .testMicrophone(let file) = options.mode { testAudio = file }
            let isTest = testAudio != nil
            let paths = options.paths
            try paths.prepare()
            // A second copy would fight over the key and the files. Show the first one instead.
            guard let lock = try InstanceLock(url: paths.lock) else {
                NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                    .first { $0 != .current }?.activate()
                return NSApp.terminate(nil)
            }
            self.lock = lock
            let defaults = isTest ? UserDefaults(suiteName: "com.alldeploy.tadpole.test")! : .standard
            let model = try AppModel(paths: paths, settings: AppSettings(defaults: defaults), defaults: defaults,
                                     engines: options.engines(paths: paths, defaults: defaults), connection: options.connection, testAudio: testAudio)
            let controller = AppController(model: model)
            controller.installMainMenu()
            if !isTest {
                Task { await model.shortcut.refresh() }
                model.updates.start()
            }
            self.model = model
            self.controller = controller
            if !isLogin { controller.showWindow(model.needsSetup ? .setup : .history) }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Tadpole could not start"
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller?.showWindow()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model?.permissions.refresh()
        model?.hotKeys.checkSystem()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        // What is running is finished below, but nothing new starts.
        model.center.acceptsRecordings = false
        model.updates.isQuitting = true
        Task {
            let unsaved = await model.quit()
            Focus.restNow()
            if !unsaved.isEmpty { offer(unsaved) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// The last chance to keep them.
    private func offer(_ texts: [String]) {
        let alert = NSAlert()
        alert.messageText = texts.count == 1 ? "A text could not be saved" : "\(texts.count) texts could not be saved"
        alert.informativeText = "The disk may be full. Copy the text and paste it somewhere else. The recording is still in History, where you can transcribe it again."
        alert.addButton(withTitle: "Copy and Quit")
        alert.addButton(withTitle: "Quit")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { SystemClipboard.shared.write(texts.joined(separator: "\n\n")) }
    }
}

MainActor.assumeIsolated {
    let options: DeveloperOptions
    do { options = try DeveloperOptions(Array(CommandLine.arguments.dropFirst())) } catch {
        FileHandle.standardError.write(Data("Tadpole: \(error.localizedDescription)\n".utf8))
        exit(2)
    }
    if options.mode == .removeLoginItem {
        // For removing the app with a script. Only the app itself may do this.
        LoginItem().set(false)
        exit(0)
    }
    if options.mode == .applyDictationKey {
        // Used by the LaunchAgent of the Dictation key at login, because macOS forgets the mapping at a restart.
        Task {
            await DictationKey().refresh()
            exit(0)
        }
        RunLoop.main.run()
    }
    if case .feed(let file) = options.mode {
        Task { exit(await DeveloperMode.feed(file, options)) }
        RunLoop.main.run()
    }
    let app = NSApplication.shared
    let delegate = AppDelegate(options: options)
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
