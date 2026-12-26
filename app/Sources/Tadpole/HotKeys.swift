import AppKit
import Carbon
import TadpoleCore

/// The dictation key, and Escape while recording. Uses system hot keys, which need no permission.
@MainActor
final class HotKeys: ObservableObject {
    /// Set while another app owns the dictation key.
    @Published private(set) var problem: String?
    /// Set while macOS itself uses the dictation key. Claiming it reports no error then.
    @Published private(set) var clash: String?
    /// Returns whether this press began a recording.
    var onDictate: () -> Bool = { false }
    /// Whether the user turned hold to talk on. Otherwise only presses count.
    var allowsHold: () -> Bool = { false }
    /// The key that began the recording was held and is let go now.
    var onLetGo: () -> Void = {}
    var onEscape: () -> Void = {}
    /// How the problem calls the key.
    var name: (HotKey) -> String = KeyNames.name

    private enum Slot: UInt32 { case dictate = 1, escape = 2 }
    private var key: HotKey?
    private var registered: EventHotKeyRef?
    private var escape: EventHotKeyRef?
    private var retry: Timer?
    private var lastPress = -TimeInterval.infinity
    private var hold = HoldToTalk()
    private var lastLetGo = -TimeInterval.infinity
    private var watching: Task<Void, Never>?
    /// Escape together with the modifiers of the shortcut, which are down while it is held.
    private var heldEscape: EventHotKeyRef?
    /// Only what the keyboard itself says. Tests press their own keys.
    var isKeyDown: (UInt32) -> Bool = { CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0)) }
    private static weak var shared: HotKeys?
    /// False in developer modes: the real app may be running and needs its keys.
    private let isActive: Bool

    init(isActive: Bool) {
        self.isActive = isActive
        Self.shared = self
        let types = [kEventHotKeyPressed, kEventHotKeyReleased].map { EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0)) }
        InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let slot = id.id, isPress = GetEventKind(event) == UInt32(kEventHotKeyPressed), time = GetEventTime(event)
            MainActor.assumeIsolated { isPress ? HotKeys.shared?.pressed(slot, at: time) : HotKeys.shared?.released(slot, at: time) }
            return noErr
        }, types.count, types, nil, nil)
    }

    func use(_ key: HotKey) {
        self.key = key
        checkSystem()
        register()
    }

    /// The user can change the shortcuts of macOS at any time.
    func checkSystem() {
        let found = isActive ? key.flatMap { SystemShortcuts.clash($0) } : nil
        if clash != found { clash = found }
    }

    /// Gives the key up while the user picks a new one in Settings.
    func suspend() {
        release(&registered)
        retry?.invalidate()
        retry = nil
    }

    func resume() { register() }

    /// Escape is only taken while recording. The end of a recording is also the end of holding the key.
    func setEscape(_ active: Bool) {
        if !active {
            release(&escape)
            endHold()
        } else if escape == nil {
            _ = register(.escape, slot: .escape, exclusive: false, into: &escape)
        }
    }

    /// `time` is the one of the event, as in `GetCurrentEventTime`.
    func pressed(_ slot: UInt32, at time: TimeInterval) {
        switch Slot(rawValue: slot) {
        case .dictate:
            // A worn key can bounce. Nobody means to start and stop within a fifth of a second.
            guard uptime() - max(lastPress, lastLetGo) > 0.2 else { return }
            lastPress = uptime()
            guard onDictate(), allowsHold(), let key else { return }
            hold.begin(at: time)
            watch(key)
        case .escape: onEscape()
        case nil: break
        }
    }

    func released(_ slot: UInt32, at time: TimeInterval) {
        guard Slot(rawValue: slot) == .dictate else { return }
        if hold.release(at: time) { letGo() } else { endHold() }
    }

    /// Looks at the key until it is let go, because macOS may not report that. The recording has started already.
    private func watch(_ key: HotKey) {
        watching?.cancel()
        watching = Task { [weak self] in
            while !Task.isCancelled, let self, self.look(key) { try? await Task.sleep(for: .milliseconds(50)) }
        }
    }

    /// Returns whether to look again.
    private func look(_ key: HotKey) -> Bool {
        let time = GetCurrentEventTime()
        if hold.look(isDown: isKeyDown(key.keyCode), at: time) {
            letGo()
            return false
        }
        if hold.isHeld(at: time), heldEscape == nil, let escape = Self.escape(whileHolding: key) {
            _ = register(escape, slot: .escape, exclusive: false, into: &heldEscape)
        }
        return hold.needsLook(at: time)
    }

    /// Escape as it arrives while the shortcut is down. Not with Command: Option + Command + Escape is Force Quit.
    static func escape(whileHolding key: HotKey) -> HotKey? {
        let escape = HotKey(keyCode: HotKey.escape.keyCode, modifiers: key.modifiers)
        return key.modifiers == 0 || key.modifiers & UInt32(cmdKey) != 0 || escape == key ? nil : escape
    }

    private func letGo() {
        lastLetGo = uptime()
        endHold()
        onLetGo()
    }

    private func endHold() {
        hold.end()
        watching?.cancel()
        watching = nil
        release(&heldEscape)
    }

    private func register() {
        release(&registered)
        retry?.invalidate()
        retry = nil
        guard let key else { return }
        // Exclusive: other apps that also use this key do not react to it while we have it.
        let status = register(key, slot: .dictate, exclusive: true, into: &registered)
        guard status != noErr else { problem = nil; return }
        problem = Self.problem(name(key), status)
        retry = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.register() }
        }
    }

    static func problem(_ name: String, _ status: OSStatus) -> String {
        // "the Dictation key" begins the sentence here.
        let name = name.prefix(1).uppercased() + name.dropFirst()
        return status == OSStatus(eventHotKeyExistsErr) ? "\(name) is used by another app. Quit that app or choose another shortcut in Settings."
            : "\(name) could not be claimed (error \(status)). Choose another shortcut in Settings."
    }

    private func register(_ key: HotKey, slot: Slot, exclusive: Bool, into ref: inout EventHotKeyRef?) -> OSStatus {
        guard isActive else { return noErr }
        let id = EventHotKeyID(signature: OSType(0x5472_7363), id: slot.rawValue)
        return RegisterEventHotKey(key.keyCode, key.modifiers, id, GetEventDispatcherTarget(),
                                   exclusive ? OptionBits(kEventHotKeyExclusive) : 0, &ref)
    }

    private func release(_ ref: inout EventHotKeyRef?) {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }
}

enum KeyNames {
    private static let special: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
        kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
        kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete", kVK_ForwardDelete: "Forward Delete",
        kVK_Escape: "Escape", kVK_LeftArrow: "Left", kVK_RightArrow: "Right", kVK_UpArrow: "Up", kVK_DownArrow: "Down",
        kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "Page Up", kVK_PageDown: "Page Down", kVK_Help: "Help",
    ]

    static func isFunctionKey(_ code: Int) -> Bool { special[code]?.first == "F" && code != kVK_ForwardDelete }

    static func name(_ key: HotKey) -> String {
        var text = ""
        for (flag, symbol) in [(controlKey, "\u{2303}"), (optionKey, "\u{2325}"), (shiftKey, "\u{21E7}"), (cmdKey, "\u{2318}")]
        where key.modifiers & UInt32(flag) != 0 { text += symbol }
        return text + (special[Int(key.keyCode)] ?? character(UInt16(key.keyCode))?.uppercased() ?? "Key \(key.keyCode)")
    }

    /// Without symbols, for VoiceOver and for sentences.
    static func spoken(_ key: HotKey) -> String {
        let names = [(controlKey, "Control"), (optionKey, "Option"), (shiftKey, "Shift"), (cmdKey, "Command")]
            .filter { key.modifiers & UInt32($0.0) != 0 }.map(\.1)
        return (names + [name(HotKey(keyCode: key.keyCode))]).joined(separator: " + ")
    }

    /// What a key types without modifiers in the current keyboard layout.
    static func character(_ code: UInt16, modifiers: UInt32 = 0) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        var dead: UInt32 = 0, length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let status = data.withUnsafeBytes {
            UCKeyTranslate($0.baseAddress!.assumingMemoryBound(to: UCKeyboardLayout.self), code, UInt16(kUCKeyActionDown), modifiers,
                           UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &length, &characters)
        }
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: characters, count: length)
    }

    /// The key that means V for Command shortcuts, which differs between keyboard layouts.
    static func pasteKeyCode() -> CGKeyCode {
        let command = UInt32(cmdKey >> 8)
        return (0..<UInt16(50)).first { character($0, modifiers: command)?.lowercased() == "v" } ?? CGKeyCode(kVK_ANSI_V)
    }

    /// Tadpole presses this one itself to paste. As the shortcut, it would start a recording instead.
    static func isPaste(_ key: HotKey) -> Bool { key == HotKey(keyCode: UInt32(pasteKeyCode()), modifiers: UInt32(cmdKey)) }

    static func modifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var result = 0
        if flags.contains(.command) { result |= cmdKey }
        if flags.contains(.option) { result |= optionKey }
        if flags.contains(.control) { result |= controlKey }
        if flags.contains(.shift) { result |= shiftKey }
        return UInt32(result)
    }
}
