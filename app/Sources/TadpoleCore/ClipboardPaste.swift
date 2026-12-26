import Foundation

public enum SavedClipboard<Contents> {
    case contents(Contents)
    /// Reading would make macOS ask the user, or is not allowed.
    case notAllowed
    /// At least one part could not be read, or it is very large. A partial copy would destroy the rest.
    case unreadable
}

/// What the paste logic needs from the clipboard. AppKit implements it in the app, a fake one in the tests.
@MainActor
public protocol Clipboard: AnyObject {
    associatedtype Saved
    var changeCount: Int { get }
    func save() -> SavedClipboard<Saved>
    /// Offers the text as a promise and calls `onRead` when some app asks for it.
    func offer(_ text: String, onRead: @escaping @MainActor () -> Void)
    /// For a text that stays. `isPassing`: the user did not ask for it, so it stays on this Mac.
    func write(_ text: String, isPassing: Bool)
    /// Returns false, without having changed anything, if the contents cannot be put back completely.
    func restore(_ saved: Saved) -> Bool
    /// Marked by a password manager.
    func isSecret(_ saved: Saved) -> Bool
}

/// How macOS treats this app when it reads the clipboard.
public enum ClipboardAccess: Equatable, Sendable {
    /// macOS has never asked. The first read of another app's contents may bring up a question.
    case untested
    case asks, allowed, denied

    /// `untestedIsSilent`: a read on the Setup page showed that this macOS does not ask.
    public func mayRead(untestedIsSilent: Bool) -> Bool { self == .allowed || (self == .untested && untestedIsSilent) }
}

/// Where the keyboard focus is. Taken when the user stops talking and again right before pasting.
public struct FocusSnapshot: Equatable, @unchecked Sendable {
    public var app: Int32
    /// The focused element and its window, if the app tells.
    public var element: AnyHashable?
    public var window: AnyHashable?
    public var role: String?
    /// The app that the window belongs to. Not always `app`: Spotlight and the like show their panel over the app in front.
    public var windowOwner: Int32?

    public init(app: Int32, element: AnyHashable? = nil, window: AnyHashable? = nil, role: String? = nil, windowOwner: Int32? = nil) {
        self.app = app
        self.element = element
        self.window = window
        self.role = role
        self.windowOwner = windowOwner
    }

    /// `elementIsGone`: the old element no longer exists. Web pages replace their fields while they are in
    /// use, so then a field of the same kind in the same window counts as the same place.
    public func isSamePlace(as now: FocusSnapshot, elementIsGone: Bool) -> Bool {
        guard app == now.app else { return false }
        // Some apps, such as code editors, never told where the focus was. Then at least no panel of another app may have it now.
        guard let element else { return now.windowOwner == nil || now.windowOwner == app }
        if element == now.element { return true }
        return elementIsGone && now.element != nil && window != nil && window == now.window && role == now.role
    }
}

public enum PasteTarget: Equatable, Sendable {
    case editable
    /// Certainly not a text field, such as a button.
    case notEditable
    /// Web pages, remote desktops: paste, but it may not arrive.
    case unknown
    /// A password field, or the app has secure input on.
    case secure
    /// A terminal that lets no other app see the keys. The user chose that in its menu.
    case secureTerminal
    /// The focus is no longer where it was when the user stopped talking.
    case moved
}

public enum Delivery: Equatable, Sendable {
    case pasted
    /// Pasted, but the old clipboard contents are gone, for the reason given.
    case pastedNotRestored(String)
    /// Not there, or nobody knows. The clipboard has its old contents again, and the box offers the text to copy.
    /// The first sentence is the title in the box.
    case notPasted(String)

    /// Command-V was sent, and nobody read the text.
    public static let notTaken = "Not pasted. The app did not take it."
    static let notAnswering = "Not pasted. The app does not answer."
    static let notTold = "Not sure it arrived. This app does not tell."
    static let notShown = "Not sure it arrived. The text field does not show it."

    public var note: String? {
        switch self {
        case .pasted: return nil
        case .pastedNotRestored(let reason), .notPasted(let reason): return reason
        }
    }
}

/// What a text field tells about its cursor.
public struct FieldState: Equatable, @unchecked Sendable {
    public var field: AnyHashable?
    public var window: AnyHashable?
    /// The one that the window belongs to.
    public var app: Int32?
    public var cursor: Int
    /// The last characters before the cursor.
    public var text: String
    public init(field: AnyHashable? = nil, window: AnyHashable? = nil, app: Int32? = nil, cursor: Int = 0, text: String = "") {
        self.field = field
        self.window = window
        self.app = app
        self.cursor = cursor
        self.text = text
    }
}

/// Pastes through the clipboard and puts the old contents back as soon as the other app has the text, unless
/// something else was copied since.
@MainActor
public final class ClipboardPaste<Board: Clipboard> {
    private let board: Board
    /// How long to wait for the other app to read the text. A web page can be busy for seconds while its browser still answers.
    public var readTimeout: TimeInterval = 5
    /// How long the text stays after the read once it is proven to be in the field. Some apps read more than once.
    public var shortest: TimeInterval = 0.05
    /// How long an app gets that just woke up, and the first look for a proof.
    public var doubtTime: TimeInterval = 0.5
    /// How long the text stays, counted from the keys, for a field that can be read and does not show it yet. A read is no
    /// proof: a clipboard manager may have done it, with the app still to come. It would then paste the old contents.
    public var proofTime: TimeInterval = 5
    /// How long the text stays after the read if the field cannot be read.
    public var blindTime: TimeInterval = 2
    /// How long the text stays, counted from the keys, for an app that hangs.
    public var hangTime: TimeInterval = 15
    /// Apps that hung to the end. They still have a Command-V to handle, and a second one would paste the next text twice.
    private var unhandled: Set<Int32> = []
    /// When a text was last given up on, by app. Its Command-V may still be waiting, right before or after the one of the next text.
    private var unproven: [Int32?: TimeInterval] = [:]

    public init(board: Board) { self.board = board }

    /// `check` looks at the focus. It runs before anything else and again right before the clipboard is touched.
    /// `field` reads enough before the cursor to find the text there, which is proof that the app has it. Nil if it cannot be read.
    /// `onTaken` is called once, as soon as the app has the text. Never if that is uncertain.
    /// `isHanging` asks the app whether it still reacts. If not, it has yet to handle the Command-V, and would paste the
    /// old contents, maybe a password, if they were back when it wakes up.
    /// `app` is the one that `isHanging` asks.
    /// `previous` reads the character before the cursor, for the space between the old and the new text.
    public func deliver(_ text: String, permitted: Bool, app: Int32? = nil, previous: () async -> Character? = { nil },
                        field: @escaping @MainActor (String) async -> FieldState? = { _ in nil },
                        onTaken: @escaping @MainActor () -> Void = {}, isHanging: () async -> Bool = { false },
                        check: () async -> PasteTarget, pressPaste: () -> Bool) async -> Delivery {
        guard permitted else { return .notPasted("Not pasted. Allow pasting in Setup.") }
        if let app, unhandled.contains(app) {
            if await isHanging() { return .notPasted(Delivery.notAnswering) }
            // It answers a moment before it gets to the old keys.
            try? await Task.sleep(for: .seconds(doubtTime))
            unhandled.remove(app)
        }
        let first = await check()
        if let reason = Self.refusal(first) { return .notPasted(reason) }
        let last = await previous()
        var state = await field(text), isClear = first == .editable

        // Saving can take a moment, and so can looking at the focus. What the user copies meanwhile must be saved too.
        var found: (saved: SavedClipboard<Board.Saved>, target: PasteTarget)?
        for _ in 0..<4 where found == nil {
            let count = board.changeCount
            let saved = board.save()
            // An app can miss one question. Without this state nothing could be proven later.
            if state == nil { state = await field(text) }
            let target = await check()
            if let reason = Self.refusal(target) { return .notPasted(reason) }
            // The app tells about its field only now, so it is asked once more. A check mark needs the state before the paste.
            let isLate = target == .editable && !isClear && state == nil
            isClear = target == .editable
            if board.changeCount == count, !isLate { found = (saved, target) }
        }
        guard let (saved, target) = found else { return .notPasted("Not pasted. The clipboard keeps changing.") }
        let before = state, joined = PasteRule.joined(text, after: last ?? before?.text.last)
        if case .unreadable = saved { return .notPasted("Not pasted. Your clipboard could not be saved.") }

        // From here to the keys nothing waits, so nobody can read the text before the app is asked to.
        var readAt: TimeInterval?
        board.offer(joined) { if readAt == nil { readAt = uptime() } }
        let offered = board.changeCount
        guard pressPaste() else { return notPasted("Not pasted. The keys did not work.", saved, offered, text) }
        let pressedAt = uptime()
        while readAt == nil, board.changeCount == offered, uptime() < pressedAt + readTimeout { try? await Task.sleep(for: .milliseconds(5)) }
        /// Waits while the app hangs, and then a moment more, in which it gets to the keys. Returns whether it still hangs.
        func waitForAnswer(or isDone: () -> Bool) async -> Bool {
            var wokeAt: TimeInterval?
            while !isDone(), board.changeCount == offered, await isHanging() {
                guard uptime() < pressedAt + hangTime else { return true }
                try? await Task.sleep(for: .milliseconds(10))
                wokeAt = uptime()
            }
            while let wokeAt, !isDone(), board.changeCount == offered, uptime() < wokeAt + doubtTime { try? await Task.sleep(for: .milliseconds(5)) }
            return false
        }
        let stillHangs = await waitForAnswer { readAt != nil }
        guard let readAt else {
            unproven[app] = uptime()
            // A field takes every paste, so there the Command-V is still to come. Where the focus is unclear, nobody knows.
            let result = notPasted(stillHangs ? Delivery.notAnswering : Delivery.notTaken, saved, offered, text, isPending: true)
            // Asked again, because the wait also ends when the user copies something.
            if let app, await isHanging() { unhandled.insert(app) }
            return result
        }

        // A read is no proof: a clipboard manager reads everything. The text in the field is. Some pages even put a
        // paste into their field although it did not have the focus, and the cursor with it.
        var isTaken = false
        func taken() {
            if !isTaken { onTaken() }
            isTaken = true
        }
        let isReadable = target == .editable && before != nil
        if target == .editable, !isReadable, !(await isHanging()) { taken() }
        let proof = Proof()
        let search = Task { @MainActor in
            while !Task.isCancelled, !proof.isFound {
                if let now = await field(joined), PasteRule.hasArrived(joined, before: before, now: now, app: app) { proof.isFound = true } else {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
        defer { search.cancel() }
        // An app that is slow to answer must not hold up the clipboard, so this only looks at the result.
        while !proof.isFound, uptime() < readAt + doubtTime { try? await Task.sleep(for: .milliseconds(5)) }
        // Maybe only a clipboard manager has read it so far.
        let askedAt = uptime()
        var hangsOn = await waitForAnswer { proof.isFound }
        // Asked again, because the wait also ends when the user copies something.
        if !hangsOn, !proof.isFound, board.changeCount != offered { hangsOn = await isHanging() }
        if !hangsOn {
            // The app answers, but its page may still be busy.
            let woke = uptime() - askedAt > doubtTime ? uptime() : nil
            let blindEnd = (woke ?? readAt) + blindTime, end = isReadable ? max(blindEnd, (woke ?? pressedAt) + proofTime) : blindEnd
            while !proof.isFound, uptime() < (board.changeCount == offered ? end : blindEnd) {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        // Then somebody else read it, and the Command-V is still to come. Not where the focus is unclear: an app that never
        // answers looks the same.
        let isUnhandled = hangsOn && target == .editable && !proof.isFound
        if let app, isUnhandled { unhandled.insert(app) }
        while uptime() < readAt + shortest { try? await Task.sleep(for: .milliseconds(5)) }
        unproven = unproven.filter { uptime() < $0.value + 60 }
        if proof.isFound, !unproven.isEmpty {
            taken()
            let end = uptime() + blindTime
            while board.changeCount == offered, uptime() < end { try? await Task.sleep(for: .milliseconds(5)) }
        }
        // Proof means that this app is through with its keys. It says nothing about others.
        if proof.isFound { unproven[app] = nil } else if isReadable || target == .unknown { unproven[app] = uptime() }
        let isPending = !proof.isFound && (isReadable || hangsOn || target == .unknown)
        if isPending, let note = keepSecret(saved, offered, joined) {
            return .notPasted((isReadable ? Delivery.notShown : Delivery.notTold) + note)
        }
        let isBack = putBack(saved, offered, text)
        if proof.isFound || target == .editable && !isReadable && !isUnhandled { taken() }
        guard isTaken, !isUnhandled || proof.isFound else {
            return .notPasted((isReadable ? Delivery.notShown : Delivery.notTold) + (isBack ? "" : Self.gone))
        }
        if isBack { return .pasted }
        if case .notAllowed = saved { return .pastedNotRestored("Pasted. Setup shows how to keep your clipboard.") }
        return .pastedNotRestored("Pasted." + Self.gone)
    }

    @MainActor
    private final class Proof { var isFound = false }

    private static var gone: String { " Your earlier clipboard is gone." }

    /// A copied password does not come back while a Command-V may still be waiting, because it would land in that app,
    /// maybe in plain sight. The text stays instead: it is what the app was meant to get. Nil if there is no password.
    private func keepSecret(_ saved: SavedClipboard<Board.Saved>, _ offered: Int, _ text: String) -> String? {
        guard board.changeCount == offered, case .contents(let contents) = saved, board.isSecret(contents) else { return nil }
        board.write(text, isPassing: true)
        return " Your copied password is gone."
    }

    private func notPasted(_ reason: String, _ saved: SavedClipboard<Board.Saved>, _ offered: Int, _ text: String, isPending: Bool = false) -> Delivery {
        if isPending, let note = keepSecret(saved, offered, text) { return .notPasted(reason + note) }
        return .notPasted(reason + (putBack(saved, offered, text) ? "" : Self.gone))
    }

    /// Returns false if the old contents are lost. Then the text stays there, as real text that outlives this app.
    private func putBack(_ saved: SavedClipboard<Board.Saved>, _ offered: Int, _ text: String) -> Bool {
        // Someone copied something newer: theirs stays.
        guard board.changeCount == offered else { return true }
        if case .contents(let contents) = saved, board.restore(contents) { return true }
        board.write(text, isPassing: true)
        return false
    }

    private static func refusal(_ target: PasteTarget) -> String? {
        switch target {
        case .editable, .unknown: return nil
        case .notEditable: return "Not pasted. No text field here."
        case .moved: return "Not pasted. You moved to another place."
        case .secure: return "Not pasted. Password field active."
        case .secureTerminal: return "Not pasted. Secure Keyboard Entry is on."
        }
    }
}
