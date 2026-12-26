import Foundation

/// Decides whether text may be pasted, and what exactly.
public enum PasteRule {
    public enum FrontApp: CaseIterable, Sendable {
        case own, finder, terminal, other
        private static let terminals: Set<String> = [
            "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty",
            "com.github.wez.wezterm", "dev.warp.Warp-Stable", "co.zeit.hyper",
        ]
        /// Code editors built on VS Code, which all have this file. Asking them about their focus turns on their
        /// screen reader mode, so they are not asked. The focus is nearly always in an editor, a terminal or a chat field.
        static func isEditor(_ bundle: URL?) -> Bool {
            bundle.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Resources/app/product.json").path) } ?? false
        }
        public init(isOwn: Bool, bundleID: String?, bundle: URL? = nil) {
            self = isOwn ? .own : bundleID == "com.apple.finder" ? .finder : Self.terminals.contains(bundleID ?? "") || Self.isEditor(bundle) ? .terminal : .other
        }
    }
    private static let browsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary", "org.chromium.Chromium", "com.brave.Browser",
        "com.microsoft.edgemac", "com.vivaldi.Vivaldi", "company.thebrowser.Browser", "company.thebrowser.dia", "com.operasoftware.Opera",
    ]

    /// The end of a text, enough to recognise it before the cursor.
    public static func tail(_ text: String) -> String { String(plain(text).suffix(40)) }

    /// `before`: what stands before the cursor. Pages may show spaces as another kind and add one at the end.
    public static func isArrived(_ text: String, before: String) -> Bool {
        let tail = tail(text), before = plain(before)
        guard !tail.isEmpty, before.hasSuffix(tail) else { return false }
        // "book" does not end with the word "ok". A long text is cut anywhere.
        guard tail == plain(text), let first = tail.first, let last = before.dropLast(tail.count).last else { return true }
        return !((first.isLetter || first.isNumber) && (last.isLetter || last.isNumber))
    }

    /// How much of a field to read, in UTF-16 units: the end of the text, and a little that was typed after it.
    public static func window(_ text: String) -> Int { tail(text).utf16.count + 24 }

    /// Whether the text came into the field. Another change is no proof: apps may report late what was typed or clicked earlier.
    /// `app` is where the user dictated. A panel like Spotlight belongs to another app than the one in front, so the field itself counts first.
    public static func hasArrived(_ text: String, before: FieldState?, now: FieldState, app: Int32? = nil) -> Bool {
        if let app = before?.app ?? app, let other = now.app, app != other { return false }
        guard let before else { return isArrived(text, before: now.text) }
        guard now.field == before.field else {
            // Some pages make a new field for the text.
            return now.window == before.window && isArrived(text, before: now.text) && !isArrived(text, before: before.text)
        }
        // The text went in where the cursor was, and moved it by its own length, or more if the user typed on.
        let length = text.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count, moved = now.cursor - before.cursor
        // Some editors keep an invisible character in an empty field, which goes away with the first text.
        let signs = before.text.unicodeScalars.reversed().prefix { "\u{FEFF}\u{200B}\u{2060}".unicodeScalars.contains($0) }.count
        if moved < length, moved + signs > 0, (moved + signs) * 5 >= length * 4,
           isArrived(text, before: now.text), !isArrived(text, before: before.text) { return true }
        guard moved > 0, moved * 5 >= length * 4 else { return false }
        let isWhole = moved <= now.text.utf16.count
        let new = isWhole ? String(decoding: Array(now.text.utf16.suffix(moved)), as: UTF16.self) : now.text
        // "la" that becomes "latest" has no new word "test".
        func isWord(_ character: Character?) -> Bool { character.map { $0.isLetter || $0.isNumber } ?? false }
        if isWhole, isWord(text.first), isWord(new.first), isWord(now.text.dropLast(new.count).last) { return false }
        // Fields change quotes, spaces or capitals, so only the words count. Without words, the signs do.
        let expected = words(isWhole ? text : tail(text))
        guard !expected.isEmpty else { return plain(new).contains(tail(text)) }
        let found = words(new)
        if isWhole, found.starts(with: expected) { return true }
        // A letter typed just before, or a field that counts in its own way. The first word of a tail may be cut.
        guard !isWhole || moved * 5 <= length * 6 + 15 else { return false }
        let part = isWhole ? expected : Array(expected.dropFirst())
        return !part.isEmpty && found.indices.contains { found[$0...].starts(with: part) }
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    private static func plain(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The switch that makes an app tell about its focus. Browsers need the one of screen readers, which can
    /// disturb other apps. Electron apps have their own, which everything else ignores.
    public static func focusSwitch(_ bundleID: String?, bundle: URL? = nil) -> String? {
        guard let bundleID, !FrontApp.isEditor(bundle) else { return nil }
        return browsers.contains(bundleID) ? "AXEnhancedUserInterface" : "AXManualAccessibility"
    }

    public enum Focus: CaseIterable, Sendable {
        /// A text field that can be changed.
        case text
        /// Certainly something else, such as a button.
        case control
        /// Anything in between, such as a web page itself, or the app tells nothing.
        case unclear
    }

    /// An unclear focus still gets the paste, because some web editors do not say that they take text. But then
    /// nobody knows whether it arrived. Terminals always take text, whatever they say about their focus. The
    /// state of the Paste menu item is no help: macOS only updates it when the menu opens, and Terminal shows it
    /// as disabled while pasting works. Our own app never needs that, and Finder would turn the text into a file.
    public static func target(_ app: FrontApp, _ focus: Focus) -> PasteTarget {
        switch (app, focus) {
        case (_, .text), (.terminal, .unclear): return .editable
        case (_, .control), (.own, _), (.finder, _): return .notEditable
        case (.other, .unclear): return .unknown
        }
    }

    public enum SecureInput: CaseIterable, Sendable {
        case off, front, other, unclear
    }

    /// Whether a password may be typed right now, which must never get dictated text. Some apps forget to turn secure input off
    /// again, which must not stop pasting everywhere: a field that says it is an ordinary one is enough if another app did it.
    /// Not in a terminal, where a question for a password looks like any other text.
    public static func secure(_ app: FrontApp, _ focus: Focus, isPassword: Bool, input: SecureInput) -> PasteTarget? {
        if isPassword { return .secure }
        if input == .off || input == .other && focus == .text && app != .terminal { return nil }
        return app == .terminal ? .secureTerminal : .secure
    }

    /// Digits and signs like # can become one, so only what is shown as one counts.
    private static func isEmoji(_ character: Character) -> Bool {
        character.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0 == "\u{FE0F}" }
    }

    /// Puts a space before the text if it would otherwise stick to the word or sentence before the cursor.
    /// `previous` is nil if there is nothing before the cursor or it cannot be read.
    public static func joined(_ text: String, after previous: Character?) -> String {
        guard let previous, let first = text.first, first.isLetter || first.isNumber || "\"'([{\u{201C}\u{2018}$\u{20AC}\u{A3}".contains(first) else { return text }
        // A straight quote may open or close, so it does not count.
        let closing = ".,;:!?)]}%\u{201D}\u{2019}\u{2026}"
        return previous.isLetter || previous.isNumber || closing.contains(previous) || isEmoji(previous) ? " " + text : text
    }
}
