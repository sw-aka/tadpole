import AppKit
import Carbon
import TadpoleCore

/// The shortcuts of macOS itself, from System Settings > Keyboard > Keyboard Shortcuts, and of VoiceOver.
enum SystemShortcuts {
    /// What the user has to know if macOS uses this key too.
    static func clash(_ key: HotKey) -> String? { clash(key, enabled: enabled(), inputSources: inputSources(), isVoiceOverOn: NSWorkspace.shared.isVoiceOverEnabled) }

    static func clash(_ key: HotKey, enabled: [HotKey], inputSources: Int, isVoiceOverOn: Bool = false) -> String? {
        // Control + Option + Space clicks what VoiceOver is at. The user can give VoiceOver Caps Lock alone, but no app is told.
        if isVoiceOverOn, Int(key.modifiers) & (controlKey | optionKey) == controlKey | optionKey {
            return "VoiceOver uses Control + Option for its own commands, so \(KeyNames.spoken(key)) may not start a dictation. Choose another shortcut, for example the Dictation key."
        }
        guard enabled.contains(key) else { return nil }
        // These two switch the input source, and do nothing while there is only one. macOS does not say what an entry is for,
        // so another use that the user gave them is missed.
        if key.keyCode == UInt32(kVK_Space), [controlKey, controlKey | optionKey].contains(Int(key.modifiers)) {
            guard inputSources > 1 else { return nil }
            return "macOS also uses \(KeyNames.spoken(key)) to switch between your keyboard layouts. That stops working while Tadpole uses it. To keep both, choose another shortcut, here or in System Settings > Keyboard > Keyboard Shortcuts > Input Sources."
        }
        return "macOS also uses \(KeyNames.spoken(key)). If you find it in System Settings > Keyboard > Keyboard Shortcuts, turn it off there, or choose another shortcut."
    }

    private static func enabled() -> [HotKey] {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let all = list?.takeRetainedValue() as? [[String: Any]] else { return [] }
        return all.compactMap(hotKey)
    }

    /// macOS lists these with the fn flag, although they work without it.
    private static let withoutFn: Set<Int> = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15,
        kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
        kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help,
    ]

    /// One entry of the list, if it is turned on and a shortcut of Tadpole can be the same.
    static func hotKey(_ entry: [String: Any]) -> HotKey? {
        guard entry[kHISymbolicHotKeyEnabled as String] as? Bool == true, let code = entry[kHISymbolicHotKeyCode as String] as? Int,
              let flags = entry[kHISymbolicHotKeyModifiers as String] as? Int, let keyCode = UInt32(exactly: code) else { return nil }
        // Fn + Control + F is another shortcut than Control + F.
        if flags & Int(kEventKeyModifierFnMask) != 0, !withoutFn.contains(code) { return nil }
        // These move windows, and need fn too.
        if (kVK_LeftArrow...kVK_UpArrow).contains(code), flags & Int(kEventKeyModifierFnMask) != 0,
           flags & (controlKey | shiftKey) == controlKey | shiftKey { return nil }
        // Left over from the Dashboard. It does nothing, and nobody can turn it off.
        if code == kVK_F12, flags & (cmdKey | optionKey | controlKey) == 0 { return nil }
        return HotKey(keyCode: keyCode, modifiers: UInt32(flags & (cmdKey | optionKey | controlKey | shiftKey)))
    }

    private static func inputSources() -> Int {
        let filter = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
                      kTISPropertyInputSourceIsSelectCapable as String: true] as [String: Any]
        return (TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource])?.count ?? 0
    }
}
