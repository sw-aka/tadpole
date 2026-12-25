import AppKit
import AVFoundation
import TadpoleCore

/// The permission to paste. macOS 27 renamed it, and 27.3 split it: "Accessibility" is now only for assistive apps
/// that Apple approved, and the other half can be limited to chosen apps.
enum PasteAccess: Equatable {
    case full, chosenApps, none

    static var current: PasteAccess {
        resolve(isTrusted: AXIsProcessTrusted(), isSplit: isSplit()) {
            if pastesAnyway { return true }
            // With chosen apps only, macOS says "trusted" but drops the Command-V, so ask about all apps.
            return isTrusted(for: allApps)
        }
    }

    /// Whether Tadpole may paste into this app. The user may have chosen just that one.
    static func mayPaste(into bundleID: String?) -> Bool { mayPaste(current, into: bundleID, isTrusted: isTrusted) }

    static func mayPaste(_ access: PasteAccess, into bundleID: String?, isTrusted: (String) -> Bool) -> Bool {
        switch access {
        case .full: return true
        case .chosenApps: return bundleID.map(isTrusted) ?? false
        case .none: return false
        }
    }

    /// Only from macOS 27.3 on.
    private static func isTrusted(for target: String) -> Bool {
        // macOS 27.0 crashes when the prompt option is missing.
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": false, targetOption: target] as CFDictionary)
    }

    /// Apple documents both in AXUIElement.h of the macOS 27.3 SDK and wants the constants used, not their values. Older
    /// SDKs do not have them, so they are looked up while the app runs.
    static let targetOption = constant("kAXTrustedCheckOptionTargetBundleIdentifier") ?? "AXTrustedCheckOptionTargetBundleIdentifier"
    static let allApps = constant("kAXTrustedCheckTargetAllApplications") ?? "*"

    static func constant(_ name: String) -> String? {
        // -2 is RTLD_DEFAULT: look in everything that is loaded.
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)?.assumingMemoryBound(to: CFString?.self).pointee as String?
    }

    static func resolve(isTrusted: Bool, isSplit: Bool, hasAllApps: () -> Bool) -> PasteAccess {
        guard isTrusted else { return .none }
        return !isSplit || hasAllApps() ? .full : .chosenApps
    }

    /// The user says that all apps are allowed, although macOS says they are not. If macOS was right, the text does
    /// not arrive, and Tadpole notices that where it can.
    static var pastesAnyway: Bool {
        get { UserDefaults.standard.bool(forKey: "pastesAnyway") }
        set { if newValue { UserDefaults.standard.set(true, forKey: "pastesAnyway") } else { UserDefaults.standard.removeObject(forKey: "pastesAnyway") } }
    }

    /// macOS was right after all when a paste does not work. Then Setup has to ask again. Earlier pastes that worked
    /// say nothing about it: they may have gone into one of the chosen apps. `appRefuses`: macOS does not let Tadpole
    /// ask this app anything. Otherwise the app just had no place for the text, or hangs, or is gone.
    static func learn(from delivery: Delivery, appRefuses: Bool) {
        if pastesAnyway, appRefuses, case .notPasted(let reason) = delivery, reason.hasPrefix(Delivery.notTaken) { pastesAnyway = false }
    }

    static func isSplit(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        (version.majorVersion, version.minorVersion) >= (27, 3)
    }

    /// As System Settings calls it.
    static func name(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        if isSplit(version) { return "System & App Protection Override" }
        return version.majorVersion == 27 ? "Device Control and Data Access" : "Accessibility"
    }

    /// From 27.3 on, macOS neither asks nor puts Tadpole on the list.
    static func steps(isSplit: Bool, hasOnlyChosenApps: Bool, mayNeedRepair: Bool) -> String {
        if hasOnlyChosenApps { return "Tadpole may only control the apps you chose, so it can paste only there. In System Settings, remove Tadpole with -, "
            + "add it again with +, click Bypass (or Override) System Protections and confirm. Did you already do that? Then click Paste Anyway." }
        return isSplit
            ? "Lets Tadpole paste where you type. In System Settings, click +, add Tadpole, click Bypass (or Override) System Protections, not Choose Apps, and confirm."
                + (mayNeedRepair ? " Is it already on the list? Then remove it and add it again." : "")
            : "Lets Tadpole paste where you type. In System Settings, turn on the switch next to Tadpole."
                + (mayNeedRepair ? " Is it already on? Then remove Tadpole from the list and add it again." : "")
    }
}

@MainActor
final class Permissions: ObservableObject {
    enum State { case granted, missing, notAsked }
    @Published private(set) var microphone = State.notAsked
    @Published private(set) var accessibility = State.missing
    @Published private(set) var clipboard = State.notAsked
    /// Why asking for the clipboard did nothing.
    @Published private(set) var clipboardHint: String?

    /// The user was in System Settings for it, so something may have gone wrong if it is still missing.
    @Published private(set) var hasAskedForAccessibility = false

    /// A closed window keeps its views, and they would go on asking macOS for ever.
    @Published var isWindowOpen = false

    private let board: SystemClipboard
    private let isPreview: Bool

    init(clipboard: SystemClipboard? = nil) {
        board = clipboard ?? .shared
        isPreview = false
        refresh()
    }

    /// For pictures of the UI. Stays as it is.
    init(preview microphone: State, accessibility: State, clipboard: State, hasAskedForAccessibility: Bool = false) {
        board = SystemClipboard(board: NSPasteboard(name: .init("tadpole-preview")), access: .denied)
        isPreview = true
        (self.microphone, self.accessibility, self.clipboard) = (microphone, accessibility, clipboard)
        self.hasAskedForAccessibility = hasAskedForAccessibility
    }

    /// macOS 27.3 can limit Tadpole to some apps, which is not enough.
    @Published private(set) var hasOnlyChosenApps = false

    /// The switch can be on for an older copy of Tadpole.
    var mayNeedRepair: Bool { hasAskedForAccessibility && accessibility != .granted }

    /// Without these two, a dictation does not end up where the user types.
    var hasEssentials: Bool { microphone == .granted && accessibility == .granted }

    func refresh() {
        if isPreview { return }
        let sound: State
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: sound = .granted
        case .notDetermined: sound = .notAsked
        default: sound = .missing
        }
        if microphone != sound { microphone = sound }
        // A new start for the next time it is allowed.
        if PasteAccess.pastesAnyway, !AXIsProcessTrusted() { PasteAccess.pastesAnyway = false }
        let access = PasteAccess.current, control: State = access == .full ? .granted : .missing
        if hasOnlyChosenApps != (access == .chosenApps) { hasOnlyChosenApps = access == .chosenApps }
        if accessibility != control { accessibility = control }
        let reading: State = board.mayRead ? .granted : board.access == .untested ? .notAsked : .missing
        if clipboard != reading { clipboard = reading }
        if reading != .notAsked { clipboardHint = nil }
    }

    /// macOS asks only once. After that, the user has to go to System Settings.
    func requestMicrophone() async -> Bool {
        if microphone == .notAsked {
            NSApp.activate()
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            refresh()
        }
        return microphone == .granted
    }

    func askForMicrophone() {
        Task { if !(await requestMicrophone()) { Self.open("Privacy_Microphone") } }
    }

    func pasteAnyway() {
        PasteAccess.pastesAnyway = true
        refresh()
    }

    func askForAccessibility() {
        // Not at once: the text would change under the pointer.
        Task { try? await Task.sleep(for: .seconds(3)); hasAskedForAccessibility = true }
        // Before macOS 27.3 this also adds the app to the list, so the user only has to turn it on.
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        // Opens the right page under all three names.
        Self.open("Privacy_Accessibility")
    }

    /// macOS only lists the app in System Settings after it has read the clipboard once.
    func askForClipboard() {
        guard clipboard == .notAsked else { return Self.open("Privacy_Pasteboard") }
        clipboardHint = board.askForAccess() ? nil : "Copy something in another app first, then try again."
        refresh()
        if clipboard == .missing { Self.open("Privacy_Pasteboard") }
    }

    static func open(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
}
