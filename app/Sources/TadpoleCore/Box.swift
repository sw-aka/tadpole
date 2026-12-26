import Combine
import Foundation

/// A message in the box. With a title, or about a problem, it is there to be read and gets a close x.
public struct BoxMessage: Equatable, Sendable {
    public var title: String?
    public var details: [String]
    public var isProblem: Bool
    /// What the box of the next recording has room for. It must be clear that it is about the one before.
    public var note: String
    /// What is left to say once a later dictation has its result, in full and as a note. Nil if that is nothing.
    /// It must stay true whatever happened since: the clipboard may have changed, and history may have been written.
    var later: Later?
    struct Later: Equatable, Sendable { let text: String, note: String }

    public init(title: String? = nil, _ details: [String?], isProblem: Bool = false, note: String? = nil) {
        self.title = title
        self.details = details.compactMap { $0 }
        self.isProblem = isProblem
        self.note = note ?? title ?? self.details.joined(separator: " ")
    }

    /// The text that did not get where it should. The box has a button that copies it.
    public internal(set) var copy: String?

    public var needsReading: Bool { title != nil || isProblem }
    /// Longer texts need longer: about four words a second, and a moment to notice them.
    public var seconds: TimeInterval { max(isProblem ? 8 : 3.5, 1 + Double(text.split(separator: " ").count) / 4) }
    public var text: String { ([title.map { $0 + "." }] + details).compactMap { $0 }.joined(separator: " ") }

    /// The message for after the next dictation. It has no `later` itself, so nothing is passed on for ever.
    var asEarlier: BoxMessage? { later.map { BoxMessage([$0.text], isProblem: isProblem, note: $0.note) } }

    private func later(_ text: String, note: String) -> BoxMessage {
        var copy = self
        copy.later = Later(text: text, note: note)
        return copy
    }
    private static let earlyLater = ("An earlier recording stopped early, see history.", "Earlier one stopped early")
    private static let unsavedLater = ("An earlier text was not saved at first, see history.", "Earlier text: see history")

    // MARK: Results

    /// `early`: why the recording ended early.
    public static func noSpeech(early: String?) -> BoxMessage {
        let message = BoxMessage([early, "No speech found."], isProblem: early != nil, note: "No speech in the last one")
        return early == nil ? message : message.later(earlyLater.0, note: earlyLater.1)
    }

    public static func nothingRecorded(_ reason: String) -> BoxMessage {
        BoxMessage(title: "Nothing recorded", [reason], isProblem: true, note: "Last one has no sound")
            .later("Nothing was recorded for an earlier one.", note: "Earlier one has no sound")
    }

    public static func failed(_ failure: Failure, isSaved: Bool, early: String?) -> BoxMessage {
        // The usual one, short. The others say what to do.
        let cause = failure == .refused ? "The other Mac refused the connection." : failure.message
        return BoxMessage(title: "Not transcribed", [early, cause, isSaved ? "The recording is in history." : unsavedRecording],
                          isProblem: true, note: "Last one not transcribed")
            .later("An earlier recording was not transcribed, see history.", note: "Earlier one not transcribed")
    }

    /// Tadpole is about to quit, but an app has not taken its text yet.
    public static let quitting = BoxMessage(["Finishing the last paste, then quitting."])

    public static func cancelled(hasAudio: Bool) -> BoxMessage {
        BoxMessage([hasAudio ? "Cancelled. Audio is in history." : "Cancelled."], note: "Last one cancelled")
    }

    /// Replaces the one above when history turns out not to work.
    public static let cancelledUnsaved = BoxMessage(title: "Cancelled", [unsavedRecording], isProblem: true, note: "Last one not saved, see menu")
        .later("An earlier recording was not saved at first, see history.", note: "Earlier one: see history")
    private static let unsavedRecording = "History could not be saved. The recording is kept."

    /// Adds that the chosen server did not do the work, to a message or as the only thing to say.
    static func usedThisMac(_ message: BoxMessage?) -> BoxMessage {
        guard var message else { return BoxMessage(["Used this Mac."], note: "Last one used this Mac") }
        message.details.append("Used this Mac.")
        return message
    }

    /// Nil if there is nothing to say. `delivery` is nil if the user closed the box before the text came.
    public static func delivered(_ delivery: Delivery?, _ text: String = "", isSaved: Bool, early: String?) -> BoxMessage? {
        let unsavedNote = "Last text not saved, see menu"
        if !isSaved, delivery == nil {
            return BoxMessage([early, "The text could not be saved. Use Copy last text in the menu."], isProblem: true, note: unsavedNote).later(unsavedLater.0, note: unsavedLater.1)
        }
        let unsaved = isSaved ? nil : "It could not be saved in history."
        let isProblem = early != nil || !isSaved
        switch delivery {
        case .notPasted(let reason):
            // The first sentence says what happened, the rest why.
            let end = reason.range(of: ". "), isKnown = reason.hasPrefix("Not pasted")
            var message = BoxMessage(title: end.map { String(reason[..<$0.lowerBound]) } ?? reason,
                                     [early, end.map { String(reason[$0.upperBound...]) }, unsaved], isProblem: isProblem,
                                     note: !isSaved ? unsavedNote : isKnown ? "Last one not pasted" : "Last one maybe not pasted")
                .later(!isSaved ? unsavedLater.0 : isKnown ? "An earlier text was not pasted. It is in history." : "An earlier text may not have arrived. It is in history.",
                       note: isSaved ? "Earlier text is in history" : unsavedLater.1)
            message.copy = text
            return message
        case .pasted, .pastedNotRestored, nil:
            let details = [early, delivery?.note, unsaved]
            guard details.contains(where: { $0 != nil }) else { return nil }
            let message = BoxMessage(details, isProblem: isProblem, note: !isSaved ? unsavedNote : early != nil ? "Last one stopped early" : "Earlier clipboard is gone")
            let later = !isSaved ? unsavedLater : earlyLater
            return isProblem ? message.later(later.0, note: later.1) : message
        }
    }
}

public enum BoxFont: Sendable { case words, label, title, detail }

/// What the box shows. The view only draws the `BoxFace` made from it.
@MainActor
public final class BoxModel: ObservableObject {
    public enum Mode: Equatable, Sendable {
        case hidden, recording, processing
        /// Another app has read the text.
        case pasted
        /// The user pressed Copy.
        case copied
        case message(BoxMessage)
    }

    @Published public internal(set) var mode: Mode = .hidden
    @Published public internal(set) var seconds = 0
    @Published public private(set) var words = ""
    /// The end of `words`, as it is shown.
    @Published public private(set) var lines: [LineBreaker.Line] = []
    /// Connection or microphone trouble.
    @Published public internal(set) var note: String?
    /// False until the microphone delivers its first sound.
    @Published public internal(set) var isLive = false
    /// The words are there already, and only the end of the recording is left. So "Transcribing" would promise too long a wait.
    @Published public internal(set) var isFinishing = false
    /// The text takes so long that the box says how much time is left.
    @Published public internal(set) var isLongWait = false
    @Published public internal(set) var progress = ProgressEstimator()
    /// The pointer came to the box. A message that has to be read stays until it leaves.
    public var isHeld = false
    public let voice = VoiceMeter()
    /// The width of a text. The app replaces this rough guess by real fonts.
    public var measure: (String, BoxFont) -> CGFloat = { text, _ in CGFloat(text.count) * 7 } { didSet { breaker = newBreaker() } }
    private lazy var breaker = newBreaker()

    public init() {}

    private func newBreaker() -> LineBreaker {
        LineBreaker(width: BoxFace.wordsWidth) { [measure] in measure($0, .words) }
    }

    func start() {
        seconds = 0
        words = ""
        lines = []
        breaker = newBreaker()
        isLive = false
        isFinishing = false
        isLongWait = false
        progress = ProgressEstimator()
        voice.reset()
        mode = .recording
    }

    func heard(samples: Int, _ loudness: Float) {
        if !isLive { isLive = true }
        // Once a second is enough for the clock.
        if samples / sampleRate != seconds { seconds = samples / sampleRate }
        voice.hear(loudness, seconds: 0.02)
    }

    /// Words that are already there never disappear, because the box would change its size.
    func show(words text: String) {
        guard text != words, text.contains(where: { !$0.isWhitespace }) else { return }
        words = text
        breaker.update(text)
        lines = breaker.last
    }

    public func face(showsWords: Bool) -> BoxFace? {
        switch mode {
        case .hidden: return nil
        case .recording: return .recording(isLive: isLive, seconds: seconds, hasWords: showsWords && !lines.isEmpty, note: note)
        case .processing: return .processing(isLong: isLongWait, isFinishing: isFinishing && showsWords, progress: progress, note: note, measure)
        case .pasted: return .done("Pasted", measure)
        case .copied: return .done("Copied", measure)
        case .message(let message): return .message(message, measure)
        }
    }
}

/// Everything about the look of one state: size, what the line does, which texts and which button.
public struct BoxFace: Equatable, Sendable {
    public enum Line: Equatable, Sendable { case voice, progress(Double), check }
    public enum Dot: Equatable, Sendable { case waiting, recording }
    public struct Row: Equatable, Sendable { public let text: String; public let font: BoxFont }

    public private(set) var size: CGSize
    public private(set) var line: Line?
    public private(set) var dot: Dot?
    public private(set) var clock: String?
    public private(set) var showsWords = false
    /// Secondary text between the line and the dot.
    public private(set) var note: String?
    /// Primary text at the screen edge, where the clock is while recording.
    public private(set) var label: String?
    /// How long the progress takes to its new place: until the next report is likely to come.
    public private(set) var pace = 0.0
    /// The label is the time left. A new number then moves nothing and is not a new text.
    public private(set) var countsDown = false
    /// With room for every number, so that the line next to it stays.
    public private(set) var labelWidth: CGFloat = 0
    /// A message, already broken into lines.
    public private(set) var rows: [Row] = []
    /// The x is always there for VoiceOver. This says when it can be seen.
    public private(set) var showsClose = false
    public private(set) var showsCloseOnHover = false
    public private(set) var closeLabel = "Close"
    /// A message about a text that can be copied. Its x is next to the button then.
    public private(set) var showsCopy = false

    /// The tadpole is the end of the voice line. Not before the microphone is live, and not with a note between them.
    public var isJoined: Bool { line == .voice && dot == .recording && note == nil }

    /// For VoiceOver, where the box itself has no text for it.
    public private(set) var status: String?

    public static let transcribing = "Transcribing", finishing = "Finishing"
    public static let small = CGSize(width: 188, height: 40)
    public static let open = CGSize(width: 340, height: 96)
    public static let padding: CGFloat = 16
    public static let wordsWidth = open.width - 2 * padding
    /// Room for a note in the wide box: next to it are the dot, the clock and at least 24 points of line.
    public static func noteRoom(clock: CGFloat) -> CGFloat { wordsWidth - clock - 8 - 8 - 12 - 12 - 24 }
    public static let rowHeight: CGFloat = 20
    /// Distance to the screen edges, with room for the shadow.
    public static let margin: CGFloat = 16
    private static let wide = CGSize(width: 340, height: 40)
    /// Next to the x.
    private static let messageWidth: CGFloat = 278
    /// Its button, and the space to the right of it, where the x is.
    public static let copySize = CGSize(width: 62, height: 28), copyInset: CGFloat = 49
    private static let maxRows = 6

    public typealias Measure = (String, BoxFont) -> CGFloat

    static func recording(isLive: Bool, seconds: Int, hasWords: Bool, note: String?) -> BoxFace {
        var face = BoxFace(size: hasWords ? open : note != nil ? wide : small)
        face.line = .voice
        face.dot = isLive ? .recording : .waiting
        face.clock = duration(seconds)
        face.showsWords = hasWords
        face.note = note
        face.showsCloseOnHover = true
        face.closeLabel = "Cancel (Escape)"
        return face
    }

    static func processing(isLong: Bool, isFinishing: Bool = false, progress: ProgressEstimator, note: String?, _ measure: Measure) -> BoxFace {
        var face = BoxFace(size: small)
        face.showsCloseOnHover = true
        face.closeLabel = "Close. The text goes to history"
        let status = isFinishing ? finishing : transcribing
        face.status = status
        face.line = .progress(progress.fraction ?? 0)
        face.pace = progress.pace
        let left = isLong ? ProgressEstimator.text(secondsLeft: progress.secondsLeft) : nil
        let label = note ?? left ?? status
        face.label = label
        face.countsDown = label == left
        // As wide as the widest of the usual ones, so that nothing moves when a digit goes or the minutes become seconds.
        let widest = face.countsDown ? [label, "About 10 min left"] : [label]
        face.labelWidth = widest.map { measure($0, .label) }.max()!.rounded(.up)
        // At least 36 points of line. That is enough next to "About 10 min left".
        if face.labelWidth > small.width - 2 * padding - 12 - 36 { face.size = wide }
        return face
    }

    static func done(_ label: String, _ measure: Measure) -> BoxFace {
        var face = BoxFace(size: CGSize(width: (measure(label, .label) + 2 * padding + 14 + 10).rounded(.up), height: small.height))
        face.line = .check
        face.label = label
        face.labelWidth = measure(label, .label).rounded(.up)
        return face
    }

    static func message(_ message: BoxMessage, _ measure: @escaping Measure) -> BoxFace {
        let text = message.details.joined(separator: " ")
        let width = measure(text, .label).rounded(.up) + 2 * padding
        if !message.needsReading, width <= open.width {
            var face = BoxFace(size: CGSize(width: width, height: small.height))
            face.rows = [Row(text: text, font: .label)]
            return face
        }
        let room = message.copy == nil ? messageWidth : open.width - padding - 10 - copySize.width - copyInset
        func lines(_ text: String, _ font: BoxFont) -> [String] { LineBreaker.lines(text, width: room) { measure($0, font) } }
        let title = message.title.map { lines($0, .title) } ?? []
        // Without a title, the text itself is the message.
        let font = message.title == nil ? BoxFont.label : .detail
        var details = message.details.map { lines($0, font) }
        // Only a very long error of the server gets here. What happened to the recording comes after it and must stay.
        while title.count + details.joined().count > maxRows, let longest = details.indices.max(by: { details[$0].count < details[$1].count }) {
            details[longest].removeLast()
            details[longest][details[longest].count - 1] += "..."
        }
        var face = BoxFace(size: .zero)
        face.rows = title.map { Row(text: $0, font: .title) } + details.joined().map { Row(text: $0, font: font) }
        face.size = CGSize(width: open.width, height: CGFloat(face.rows.count) * rowHeight + 24)
        face.showsClose = true
        face.showsCopy = message.copy != nil
        return face
    }

    /// Where the Copy button is in the panel.
    public func copyFrame(_ corner: BoxCorner, in panel: CGSize) -> CGRect? {
        guard showsCopy else { return nil }
        let box = Self.frame(size, corner, in: panel)
        return CGRect(x: box.maxX - Self.copyInset - Self.copySize.width, y: box.midY - Self.copySize.height / 2, width: Self.copySize.width, height: Self.copySize.height)
    }

    /// Where the box is in its larger, mostly empty panel. The origin is at the bottom left.
    public static func frame(_ size: CGSize, _ corner: BoxCorner, in panel: CGSize) -> CGRect {
        CGRect(x: corner.isLeft ? margin : panel.width - margin - size.width, y: corner.isTop ? panel.height - margin - size.height : margin,
               width: size.width, height: size.height)
    }

    public static func duration(_ total: Int) -> String {
        total < 3600 ? String(format: "%d:%02d", total / 60, total % 60)
            : String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }

    /// Changes when the label becomes another text, not with a number in it.
    public var labelKind: String { (label ?? "").filter { !countsDown || !$0.isNumber } }

    /// Changes when something in the row gets another place or size. With Reduce Motion, one row then fades into the other.
    public var rowLayout: String {
        let kind: String
        switch line {
        case .voice: kind = "voice"
        case .progress: kind = "progress"
        case .check: kind = "check"
        case nil: kind = ""
        }
        return "\(kind) \(size.width) \(dot != nil) \(isJoined) \(clock?.count ?? 0) \(note ?? "") \(labelKind)"
    }

    /// Nothing but the progress and numbers are different.
    fileprivate func onlyProgressed(to other: BoxFace) -> Bool {
        guard case .progress = line, case .progress = other.line else { return false }
        var copy = self
        copy.line = other.line
        copy.pace = other.pace
        return copy.sameExceptNumbers(other)
    }

    /// The dot moves aside when the clock gets another digit.
    fileprivate func sameExceptNumbers(_ other: BoxFace) -> Bool {
        guard clock?.count == other.clock?.count, labelKind == other.labelKind else { return false }
        var copy = self
        copy.clock = other.clock
        copy.label = other.label
        return copy == other
    }

    private init(size: CGSize) { self.size = size }
}

/// How the box gets from one state to the next.
public struct BoxMotion: Equatable, Sendable {
    /// `spring` has no overshoot. `fade` changes nothing but the opacity.
    public enum Curve: Sendable { case spring, easeOut, easeIn, smooth, linear, fade }
    public let curve: Curve
    public let seconds: Double
    /// Before anything moves.
    public var delay = 0.0

    public static let appear = BoxMotion(curve: .spring, seconds: 0.3)
    public static let open = BoxMotion(curve: .spring, seconds: 0.42)
    public static let fold = BoxMotion(curve: .spring, seconds: 0.32)
    /// After a note, no faster than the line that comes back.
    public static let close = BoxMotion(curve: .smooth, seconds: 0.72)
    public static let check = BoxMotion(curve: .easeOut, seconds: 0.24)
    public static let leave = BoxMotion(curve: .easeIn, seconds: 0.18)
    public static let reduced = BoxMotion(curve: .fade, seconds: 0.15)

    /// How long a text needs to fade before the box may close over it, or the line move into its place.
    public static let clearing = 0.08
    public static func clears(_ old: BoxFace, _ new: BoxFace) -> Bool {
        (old.showsWords && !new.showsWords) || (!old.rows.isEmpty && old.rows != new.rows) || (old.label != nil && new.line == .check)
    }

    /// A nil face means that the box is not there. Returns nil if nothing moves: the clock and the time left just change, and
    /// must not keep an animation running all the time.
    public static func between(_ old: BoxFace?, _ new: BoxFace?, reduceMotion: Bool) -> BoxMotion? {
        if let old, let new, old.sameExceptNumbers(new) { return nil }
        if reduceMotion { return reduced }
        guard let new else { return leave }
        guard let old else { return appear }
        var motion = moving(old, new)
        if clears(old, new) { motion.delay = clearing }
        return motion
    }

    private static func moving(_ old: BoxFace, _ new: BoxFace) -> BoxMotion {
        if old.onlyProgressed(to: new) { return BoxMotion(curve: .linear, seconds: min(max(new.pace, fold.seconds), 1.5)) }
        // From a message, the box has to shrink first.
        if new.line == .check { return old.rows.isEmpty ? check : fold }
        if old.note != nil, new.isJoined, new.size.width < old.size.width { return close }
        return new.showsWords && !old.showsWords ? open : fold
    }
}
