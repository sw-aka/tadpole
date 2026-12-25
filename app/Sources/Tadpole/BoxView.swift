import AppKit
import SwiftUI
import TadpoleCore

/// Draws the `BoxFace` of the current state. The dot and the clock sit at the screen edge and never move;
/// the box grows from its corner into the screen.
struct BoxView: View {
    /// Where it comes from and where it goes, seen from its place.
    private enum Stage {
        case before, here, after
        var scale: CGFloat { self == .before ? 0.92 : self == .here ? 1 : 0.96 }
        var offset: CGFloat { self == .before ? 8 : self == .here ? 0 : 4 }
    }

    @ObservedObject var box: BoxModel
    @ObservedObject var settings: AppSettings
    @ObservedObject var pointer: BoxPointer
    var onCopy: () -> Void = {}
    let onClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var systemReducesMotion
    @Environment(\.boxReducesMotion) private var boxReducesMotion
    private var reduceMotion: Bool { boxReducesMotion ?? systemReducesMotion }
    /// The last one stays while the box fades out.
    @State private var shown: BoxFace?
    /// What it showed right before, for movements that depend on it.
    @State private var previous: BoxFace?
    /// Counts the recordings. Each one begins with a new line and a tadpole that is alone, also right after a message.
    @State private var take = 0
    @State private var stage = Stage.before
    /// Counts how often the box has come. Each time it is a new one, without a trace of what the last one showed.
    @State private var visit = 0

    var body: some View {
        let corner = Alignment(settings.corner)
        let face = box.face(showsWords: settings.showsWords)
        ZStack(alignment: corner) {
            Color.clear
            if let shown {
                BoxBody(face: shown, previous: previous, take: take, box: box, corner: settings.corner, isHovered: pointer.isInside, isOverCopy: pointer.isOverCopy, reduceMotion: reduceMotion, onCopy: onCopy, onClose: onClose)
                    // With Reduce Motion, one size fades into the other.
                    .id(reduceMotion ? "\(visit) \(shown.size)" : "\(visit)")
                    .transition(.opacity)
            }
        }
        .scaleEffect(reduceMotion ? 1 : stage.scale, anchor: UnitPoint(settings.corner))
        .offset(y: reduceMotion ? 0 : settings.corner.isTop ? -stage.offset : stage.offset)
        .opacity(stage == .here ? 1 : 0)
        .accessibilityHidden(stage != .here)
        .padding(BoxFace.margin)
        .onChange(of: face, initial: true) { old, new in
            show(new, from: old)
            pointer.update()
        }
    }

    private func show(_ face: BoxFace?, from old: BoxFace?) {
        let motion = BoxMotion.between(stage == .here ? old : nil, face, reduceMotion: reduceMotion)?.animation
        guard let face else {
            withAnimation(motion) { stage = .after } completion: { if stage == .after { stage = .before } }
            return
        }
        if stage == .here {
            previous = old
            withAnimation(motion) {
                shown = face
                if face.dot != nil, old?.dot == nil { take += 1 }
            }
        } else {
            previous = nil
            shown = face
            visit += 1
            withAnimation(motion) { stage = .here }
        }
    }
}

/// Everything has a fixed place, counted from the screen corner. Only the outline and the line change their size.
/// Inside the outline, what fades out would travel with it.
private struct BoxBody: View {
    let face: BoxFace
    let previous: BoxFace?
    let take: Int
    let box: BoxModel
    let corner: BoxCorner
    let isHovered: Bool
    let isOverCopy: Bool
    let reduceMotion: Bool
    let onCopy: () -> Void
    let onClose: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    /// When the box has grown far enough to hold its text: the springs have 5% or less to go, within the padding.
    private static let opened = BoxMotion.open.seconds * 0.76, widened = BoxMotion.fold.seconds * 0.76
    private static let room = CGSize(width: BoxPanel.size.width - 2 * BoxFace.margin, height: BoxPanel.size.height - 2 * BoxFace.margin)

    var body: some View {
        let colors = BoxColors(isDark: colorScheme == .dark, isStrong: contrast == .increased), shape = RoundedRectangle(cornerRadius: 20, style: .circular)
        ZStack(alignment: Alignment(corner)) {
            Color.clear
            if face.showsWords {
                Words(box: box, colors: colors, reduceMotion: reduceMotion)
                    .padding(.horizontal, BoxFace.padding).padding(corner.isTop ? .top : .bottom, corner.isTop ? 43 - BoxFace.rowHeight : 43)
                    .transition(.late(Self.opened))
            }
            if face.rows.isEmpty {
                row(colors)
            } else {
                message(colors)
            }
            if face.showsCopy { copy(colors) }
            close(colors)
        }
        .foregroundStyle(colors.primary)
        .frame(width: Self.room.width, height: Self.room.height)
        .clipShape(Outline(size: face.size, corner: corner))
        .background(alignment: Alignment(corner)) {
            ZStack {
                // The shadow belongs to the shape alone. Otherwise it is worked out anew for every move of the line.
                shape.fill(colors.fill).shadow(color: colors.shadow, radius: 9, y: 4)
                Backdrop().clipShape(shape)
                shape.fill(colors.fill)
                shape.strokeBorder(colors.border)
            }
            .frame(width: face.size.width, height: face.size.height)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(face.status.map { "Tadpole, \($0)" } ?? "Tadpole")
        .accessibilityAction(.escape, onClose)
    }

    /// Until the box and the line start to move.
    private var clearing: Double { previous.map { BoxMotion.clears($0, face) } == true && !reduceMotion ? BoxMotion.clearing : 0 }

    private var edge: Edge.Set { corner.isLeft ? .leading : .trailing }

    /// From the screen edge to the inside: clock or label, dot, note, line.
    @ViewBuilder private func row(_ colors: BoxColors) -> some View {
        let clock = BoxFace.padding + (face.clock.map { BoxFont.width($0, .label).rounded(.up) } ?? 0) + 8
        if let line = face.line {
            moving(line, head: clock + 4) { VoiceThread(voice: box.voice, line: line, place: $0, colors: colors, isRecording: face.dot == .recording, reduceMotion: reduceMotion) }
                .id(reduceMotion ? "\(take) \(face.rowLayout)" : "\(take)").transition(.late(0.1))
        }
        if let note = face.note {
            // The line has to be gone from there first.
            let delay = previous?.isJoined == true && !reduceMotion ? TadpoleShape.letGo + TadpoleShape.leaving : Self.widened
            place(text(note, .label).foregroundStyle(colors.secondary).truncationMode(.tail)
                .frame(width: noteWidth(note)).help(note), clock + 8 + 12)
                .id(note).transition(.late(delay))
        }
        if let line = face.line, let dot = face.dot {
            // Not a part of the line, so that it fades where it is when the recording stops.
            moving(line, head: clock + 4) { Light(voice: box.voice, dot: dot, place: $0, colors: colors, reduceMotion: reduceMotion) }
                .id(reduceMotion ? "\(take) \(face.rowLayout)" : "\(take)").transition(.late(0.1))
            place(Color.clear.frame(width: 8, height: 8).accessibilityElement()
                .accessibilityLabel(dot == .recording ? "Recording" : "Starting the microphone"), clock)
        }
        if let clock = face.clock {
            place(text(clock, .label).fixedSize().foregroundStyle(colors.secondary)
                .opacity(hidesText ? 0 : 1).animation(.easeInOut(duration: 0.16), value: hidesText)
                .transaction(value: clock) { $0.animation = nil }
                .accessibilityLabel("Elapsed time \(clock)"), BoxFace.padding)
                .transition(.late(0.1))
        }
        if let label = face.label {
            place(text(label, .label).fixedSize()
                .transaction(value: label) { $0.animation = nil }
                .opacity(hidesText ? 0 : 1).animation(.easeInOut(duration: 0.16), value: hidesText), BoxFace.padding)
                .id(face.labelKind).transition(.late(0.1 + clearing))
        }
    }

    /// In the row, at this distance from the screen edge of the box.
    private func place(_ view: some View, _ distance: CGFloat) -> some View {
        view.frame(height: BoxFace.small.height).padding(edge, distance)
    }

    private func noteWidth(_ note: String) -> CGFloat {
        min(BoxFont.width(note, .label).rounded(.up), BoxFace.noteRoom(clock: BoxFont.width(face.clock ?? "", .label).rounded(.up)))
    }

    /// Where the line and the tadpole are. The far end moves with the box; the other movements have their own time.
    private func moving(_ line: BoxFace.Line, head: CGFloat, @ViewBuilder _ content: @escaping (ThreadPlace) -> some View) -> some View {
        Beginning { came in moving(line, head: head, came: came, content) }
            .frame(width: BoxFace.open.width, height: BoxFace.small.height)
            .accessibilityHidden(true)
    }

    private func moving(_ line: BoxFace.Line, head: CGFloat, came: TimeInterval?, @ViewBuilder _ content: @escaping (ThreadPlace) -> some View) -> some View {
        let isDrawn = came != nil || reduceMotion || line != .voice, isShort = face.note != nil && line == .voice, isJoined = face.isJoined && isDrawn
        let far = face.size.width - BoxFace.padding
        // While there is no tadpole, the line ends at the label.
        let near = line == .voice ? head : line == .check ? far - 14 : BoxFace.padding + face.labelWidth + 12
        let room = BoxFace.wordsWidth - noteWidth(face.note ?? "") - (head - BoxFace.padding + 4) - 12 - 12
        var done = 1.0
        if case .progress(let fraction) = line { done = fraction }

        let wasShort = previous?.note != nil, elapsed = came.map { uptime() - $0 } ?? 0
        let draw: Animation = line == .voice && !isShort ? .meet(TadpoleShape.drawing.seconds).delay(TadpoleShape.drawing.delay) : .easeOut(duration: 0.38)
        let make: Animation = isShort ? .meet(TadpoleShape.leaving).delay(previous?.isJoined == true ? TadpoleShape.letGo : 0) : .meet(TadpoleShape.returning)
        let join: Animation = isJoined ? .linear(duration: TadpoleShape.joining).delay(TadpoleShape.joinDelay(elapsed: elapsed, afterNote: wasShort))
            : line == .voice ? .linear(duration: TadpoleShape.parting) : .linear(duration: 0.1)
        // Each layer hands its value of this moment to the next one, so that every movement keeps its own time.
        return Moving(MovingEnds(far: far, near: near, apart: line == .voice ? 1 : 0, check: line == .check ? 1 : 0, done: done)) { ends in
            Moving(isDrawn ? 1.0 : 0) { drawn in
                Moving(isShort ? 1.0 : 0) { short in
                    Moving(isJoined ? 1.0 : 0) { joined in
                        content(ThreadPlace(ends: ends, drawn: drawn, short: short, shortLength: min(70, room), joined: joined, isMirrored: corner.isLeft))
                    }
                    .animation(reduceMotion ? nil : join, value: isJoined)
                }
                .animation(reduceMotion ? nil : make, value: isShort)
            }
            .animation(reduceMotion ? nil : draw, value: isDrawn)
        }
    }

    private func message(_ colors: BoxColors) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(face.rows.enumerated()), id: \.offset) { _, row in
                text(row.text, row.font).foregroundStyle(row.font == .detail ? colors.secondary : colors.primary).frame(height: BoxFace.rowHeight)
            }
        }
        .padding(.horizontal, BoxFace.padding)
        .frame(width: face.size.width, height: face.size.height, alignment: .leading)
        .accessibilityElement(children: .combine)
        .id(face.rows.map(\.text)).transition(.late((face.showsClose ? Self.widened : 0.1) + clearing))
    }

    private func text(_ text: String, _ font: BoxFont) -> some View {
        Text(text).font(Font(font.font)).lineLimit(1)
    }

    private var showsClose: Bool { face.showsClose || (face.showsCloseOnHover && isHovered) }
    private var hidesText: Bool { face.showsCloseOnHover && isHovered }

    private func copy(_ colors: BoxColors) -> some View {
        let button = BoxFace.copySize, across = corner.isLeft ? face.size.width - BoxFace.copyInset - button.width : BoxFace.copyInset
        return Button(action: onCopy) {
            text("Copy", .label).fontWeight(.semibold).foregroundStyle(Color(hex: colors.fillHex))
                .frame(width: button.width, height: button.height)
                .background(colors.primary, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // Circular, because the outline of the default capsule is drawn with flat ends.
        .overlay {
            Capsule(style: .circular).stroke(colors.secondary, lineWidth: 2).padding(-2).opacity(isOverCopy ? 0.7 : 0)
                .allowsHitTesting(false).animation(.easeInOut(duration: 0.16), value: isOverCopy)
        }
        .help("Copy the text")
        .padding(edge, across).padding(corner.isTop ? .top : .bottom, (face.size.height - button.height) / 2)
        .transition(.late(Self.widened))
    }

    /// Always there, because VoiceOver has no pointer to hover with.
    private func close(_ colors: BoxColors) -> some View {
        // In a message it is at the top right, otherwise in place of the clock.
        let across = face.showsCopy ? (corner.isLeft ? face.size.width - 16 - 24 : 16) : face.showsClose ? (corner.isLeft ? face.size.width - 12 - 24 : 12) : 14
        let along = face.showsCopy ? (face.size.height - 24) / 2 : face.showsClose ? (corner.isTop ? 12 : face.size.height - 12 - 24) : 8
        return Button(action: onClose) {
            Cross().stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round)).frame(width: 8, height: 8)
                .frame(width: 24, height: 24)
                .background(colors.chip, in: Circle())
                .contentShape(Circle())
                .opacity(showsClose ? 1 : 0)
                .animation(.easeInOut(duration: 0.16), value: showsClose)
        }
        .buttonStyle(.plain)
        .allowsHitTesting(showsClose)
        .help(face.closeLabel)
        .accessibilityLabel(face.closeLabel)
        .padding(edge, across).padding(corner.isTop ? .top : .bottom, along)
        .id("\(across) \(along)").transition(.late(face.showsClose ? Self.widened : 0.1))
    }
}

/// The box in its corner of a larger, fixed area.
private struct Outline: Shape {
    var size: CGSize
    let corner: BoxCorner
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(size.width, size.height) }
        set { size = CGSize(width: newValue.first, height: newValue.second) }
    }

    func path(in rect: CGRect) -> Path {
        let place = CGRect(x: corner.isLeft ? rect.minX : rect.maxX - size.width, y: corner.isTop ? rect.minY : rect.maxY - size.height,
                           width: size.width, height: size.height)
        return Path(roundedRect: place, cornerRadius: 20, style: .circular)
    }
}

private struct Words: View {
    @ObservedObject var box: BoxModel
    let colors: BoxColors
    let reduceMotion: Bool

    var body: some View {
        WordsLayer(lines: box.lines, colors: colors, reduceMotion: reduceMotion)
            .frame(width: BoxFace.wordsWidth, height: 3 * BoxFace.rowHeight)
            .accessibilityElement()
            .accessibilityLabel(box.words)
    }
}

private struct WordsLayer: NSViewRepresentable {
    let lines: [LineBreaker.Line]
    let colors: BoxColors
    let reduceMotion: Bool

    func makeNSView(context: Context) -> WordsView { WordsView() }
    func updateNSView(_ view: WordsView, context: Context) {
        view.show(lines, newest: NSColor(colors.primary), older: NSColor(colors.secondary), slides: !reduceMotion)
    }
}

/// The last two lines, and room above them for the one that slides out. A full line slides up once; new and corrected words fade in where they are.
/// Core Animation moves them. SwiftUI would work out the whole box again for every frame, at five times the cost.
final class WordsView: NSView {
    struct Key: Hashable { let line: Int, index: Int, text: String, x: CGFloat }
    private(set) var words: [Key: WordView] = [:]
    /// All lines from the start of the text; it moves up behind the window.
    let sheet = FlippedView()
    private var first: Int?
    private var leaving: [WordView] = []

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        sheet.wantsLayer = true
        addSubview(sheet)
    }
    required init?(coder: NSCoder) { nil }

    func show(_ lines: [LineBreaker.Line], newest: NSColor, older: NSColor, slides: Bool) {
        let last = lines.last?.id ?? 0
        var old = words
        words = [:]
        let first = max(0, last - 1), before = sheet.layer?.position
        for line in lines where line.id >= first {
            for (index, word) in line.words.enumerated() {
                let key = Key(line: line.id, index: index, text: word.text, x: word.x), view = old.removeValue(forKey: key) ?? add(key)
                view.color = line.id == last ? newest : older
                words[key] = view
            }
        }
        // The line above fades while it slides out.
        for (key, view) in old {
            if slides, let shown = self.first, first > shown, key.line == first - 1 { leave(view) } else { view.removeFromSuperview() }
        }
        sheet.setFrameOrigin(CGPoint(x: 0, y: CGFloat(1 - first) * BoxFace.rowHeight))
        if slides, let old = self.first, first > old, let before, let layer = sheet.layer {
            let slide = CABasicAnimation(keyPath: "position.y")
            // Many lines at once would rush through empty space.
            slide.fromValue = min(before.y - layer.position.y, BoxFace.rowHeight)
            slide.toValue = 0
            slide.isAdditive = true
            slide.duration = 0.24
            slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            slide.fillMode = .backwards
            layer.add(slide, forKey: "slide \(first)")
            let gone = leaving
            leaving = []
            Task {
                try? await Task.sleep(for: .seconds(slide.duration + 0.05))
                gone.forEach { $0.removeFromSuperview() }
            }
        }
        self.first = first
    }

    private func leave(_ view: WordView) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.duration = 0.2
        fade.fillMode = .backwards
        view.layer?.opacity = 0
        view.layer?.add(fade, forKey: "fade")
        leaving.append(view)
    }

    private func add(_ key: Key) -> WordView {
        let view = WordView(key.text)
        // Between two pixels, the layer would be blurred.
        let scale = window?.backingScaleFactor ?? 2
        view.setFrameOrigin(CGPoint(x: (key.x * scale).rounded() / scale, y: CGFloat(key.line) * BoxFace.rowHeight))
        sheet.addSubview(view)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.duration = 0.14
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        // Otherwise the word can be there in full for one frame before the fade begins.
        fade.fillMode = .backwards
        view.layer?.add(fade, forKey: "fade")
        return view
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class WordView: NSView {
    private let text: String
    var color = NSColor.black { didSet { if color != oldValue { needsDisplay = true } } }

    init(_ text: String) {
        self.text = text
        super.init(frame: CGRect(x: 0, y: 0, width: ceil(BoxFont.width(text, .words)) + 2, height: BoxFace.rowHeight))
        wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let text = NSAttributedString(string: text, attributes: [.font: BoxFont.words.font, .foregroundColor: color])
        text.draw(at: CGPoint(x: 0, y: (bounds.height - text.size().height) / 2))
    }
}

/// Tells `content` when it came. The first time it is nil, so that there is something to move from.
private struct Beginning<Content: View>: View {
    @ViewBuilder let content: (TimeInterval?) -> Content
    @State private var came: TimeInterval?
    var body: some View { content(came).onAppear { came = uptime() } }
}

/// Calls `content` with every step of an animated value.
private struct Moving<Value: VectorArithmetic, Content: View>: View, Animatable {
    var animatableData: Value
    let content: (Value) -> Content
    init(_ value: Value, @ViewBuilder content: @escaping (Value) -> Content) { animatableData = value; self.content = content }
    var body: some View { content(animatableData) }
}

/// What moves together with the box.
private struct MovingEnds: VectorArithmetic {
    /// Both ends of the line, from the screen edge of the box. While recording, `near` is the centre of the tadpole and `apart` is 1.
    var far = 0.0, near = 0.0, apart = 0.0, check = 0.0, done = 0.0

    static let zero = MovingEnds()
    static func + (a: Self, b: Self) -> Self { Self(far: a.far + b.far, near: a.near + b.near, apart: a.apart + b.apart, check: a.check + b.check, done: a.done + b.done) }
    static func - (a: Self, b: Self) -> Self { Self(far: a.far - b.far, near: a.near - b.near, apart: a.apart - b.apart, check: a.check - b.check, done: a.done - b.done) }
    mutating func scale(by factor: Double) { self = Self(far: far * factor, near: near * factor, apart: apart * factor, check: check * factor, done: done * factor) }
    var magnitudeSquared: Double { far * far + near * near + apart * apart + check * check + done * done }
}

/// The line and the tadpole at one moment.
private struct ThreadPlace {
    let ends: MovingEnds
    /// From 0 to 1: the line has drawn itself, it has made room for a note, the tadpole has joined it.
    let drawn: Double, short: Double, shortLength: Double, joined: Double
    let isMirrored: Bool

    var pose: TadpoleShape.Pose { TadpoleShape.pose(joined) }
    /// Where the line ends, from the screen edge.
    var near: Double {
        let rest = ends.near + TadpoleShape.lineEnd(joined) * ends.apart, end = ends.far + (rest - ends.far) * drawn
        return end + (ends.far - shortLength - end) * short
    }

    @MainActor func thread(_ voice: VoiceLine, reduceMotion: Bool) -> Thread {
        // The voice moves the line up to the head once they are joined, otherwise up to its own end.
        Thread(far: ends.far, near: near, still: reduceMotion ? near : near - TadpoleShape.tip * pose.reach * ends.apart, isMirrored: isMirrored,
               height: reduceMotion ? 0 : voice.amplitude * 13, phase: voice.phase, check: ends.check)
    }
}

/// The line that shows the voice, then the progress, then the check mark.
private struct VoiceThread: View {
    @ObservedObject var voice: VoiceMeter
    let line: BoxFace.Line
    let place: ThreadPlace
    let colors: BoxColors
    let isRecording: Bool
    let reduceMotion: Bool

    var body: some View {
        let style = StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
        let isStill = reduceMotion && line == .voice, isSpeaking = isStill && voice.line.isSpeaking
        let thread = place.thread(voice.line, reduceMotion: reduceMotion), done = place.ends.done, ink = ink
        ZStack {
            if place.drawn > 0 {
                // The echo of the voice, and the part of the progress that is still to come.
                thread.with(\.isEcho, true).stroke(colors.echo, style: style).opacity(line == .check || isStill ? 0 : 1)
                thread.with(\.done, done).stroke(ink, style: style).opacity(isSpeaking || done <= 0 ? 0 : 1)
                if isStill { thread.with(\.height, 7).with(\.phase, 1).stroke(ink, style: style).opacity(isSpeaking ? 1 : 0) }
            }
        }
        .animation(.easeInOut(duration: 0.15), value: isSpeaking)
    }

    /// The red runs from the tail into the line, but only after they have touched.
    private var ink: AnyShapeStyle {
        let flow = place.pose.flow
        guard flow > 0, isRecording else { return AnyShapeStyle(colors.primary) }
        func point(_ distance: Double) -> UnitPoint {
            let x = distance / BoxFace.open.width
            return UnitPoint(x: place.isMirrored ? x : 1 - x, y: 0.5)
        }
        return AnyShapeStyle(LinearGradient(colors: [colors.dot, colors.primary], startPoint: point(place.near), endPoint: point(place.near + TadpoleShape.run * flow)))
    }
}

/// The recording light: a ring until the microphone is live, then the tadpole.
private struct Light: View {
    @ObservedObject var voice: VoiceMeter
    let dot: BoxFace.Dot
    let place: ThreadPlace
    let colors: BoxColors
    let reduceMotion: Bool

    var body: some View {
        let isLive = dot == .recording
        ZStack {
            TadpoleFigure(thread: place.thread(voice.line, reduceMotion: reduceMotion), head: place.ends.near, pose: place.pose).fill(colors.dot).opacity(isLive ? 1 : 0)
            Ring(head: place.ends.near, isMirrored: place.isMirrored).stroke(colors.secondary, lineWidth: 2).opacity(isLive ? 0 : 1)
        }
        .animation(.easeOut(duration: 0.16), value: isLive)
    }
}

/// The line. Distances count from the screen edge of the box. Not animatable: it is told every step.
private struct Thread: Shape {
    let far, near, still: Double
    let isMirrored: Bool
    var height: Double, phase: Double, check: Double
    var isEcho = false
    var done = 1.0

    func with<Value>(_ part: WritableKeyPath<Thread, Value>, _ value: Value) -> Thread {
        var copy = self
        copy[keyPath: part] = value
        return copy
    }

    /// From left to right in every corner, because a check mark cannot be mirrored.
    private var left: Double { isMirrored ? still : -far }
    private var width: Double { max(0, far - still) }

    /// The height at this place, counted from the screen edge.
    func wave(_ distance: Double) -> Double {
        let x = (isMirrored ? distance : -distance) - left
        let voice = VoiceLine.wave(x, width: width, height: height, phase: phase)
        guard isEcho else { return voice }
        // The echo runs into the line before the red begins.
        return voice + (VoiceLine.wave(x, width: width, height: height * 0.6, phase: phase * 0.8 + 2.2) - voice) * TadpoleShape.smooth((distance - near - TadpoleShape.run) / 30)
    }

    func path(in rect: CGRect) -> Path {
        let edge = isMirrored ? rect.minX : rect.maxX, length = max(0, far - near), begin = isMirrored ? near : -far
        let points: [CGPoint]
        if check > 0 {
            points = VoiceLine.points(width: length, height: 0, phase: 0, check: check).map { CGPoint(x: edge + begin + $0.x, y: rect.midY + $0.y) }
        } else {
            // Flat, two points are enough.
            let count = height > 0 ? 56 : 1
            points = (0...count).map { index in
                let x = begin + length * Double(index) / Double(count)
                return CGPoint(x: edge + x, y: rect.midY + wave(abs(x)))
            }
        }
        let path = Path { path in
            path.move(to: points[0])
            for (point, next) in zip(points.dropFirst(), points.dropFirst(2)) {
                path.addQuadCurve(to: CGPoint(x: (point.x + next.x) / 2, y: (point.y + next.y) / 2), control: point)
            }
            path.addLine(to: points[points.count - 1])
        }
        return done < 1 ? path.trimmedPath(from: 0, to: done) : path
    }
}

private struct TadpoleFigure: Shape {
    let thread: Thread
    let head: Double
    let pose: TadpoleShape.Pose

    func path(in rect: CGRect) -> Path {
        let side: Double = thread.isMirrored ? -1 : 1
        let centre = CGPoint(x: thread.isMirrored ? rect.minX + head : rect.maxX - head, y: rect.midY)
        func place(_ point: CGPoint) -> CGPoint { CGPoint(x: centre.x + side * point.x, y: centre.y + point.y) }
        let tail = TadpoleShape.tail(pose) { thread.wave(head - $0) }
        let outline = tail.outline.map(place)
        // All parts go around in the same direction, so that they fill as one shape. Merging the paths would cost far more.
        let area = zip(outline, outline.dropFirst() + outline.prefix(1)).reduce(0) { $0 + $1.0.x * $1.1.y - $1.1.x * $1.0.y }
        return Path { path in
            path.addLines(outline)
            path.closeSubpath()
            for (middle, radius) in [(place(tail.tip), tail.tipRadius), (centre, TadpoleShape.radius)] {
                path.move(to: CGPoint(x: middle.x + radius, y: middle.y))
                path.addArc(center: middle, radius: radius, startAngle: .zero, endAngle: .degrees(area > 0 ? 360 : -360), clockwise: area < 0)
                path.closeSubpath()
            }
        }
    }
}

/// In place of the tadpole until the microphone is live.
private struct Ring: Shape {
    let head: Double
    let isMirrored: Bool
    func path(in rect: CGRect) -> Path {
        Path(ellipseIn: CGRect(x: (isMirrored ? rect.minX + head : rect.maxX - head) - 3, y: rect.midY - 3, width: 6, height: 6))
    }
}

private struct Cross: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.minY)); path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY)); path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        }
    }
}

private struct Backdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// Almost solid, so that the text can be read over anything.
struct BoxColors {
    static let fillOpacity = 0.93
    let isDark: Bool
    /// Increase Contrast in System Settings.
    var isStrong = false
    var fillHex: Int { isDark ? 0x1C1C1E : 0xFFFFFF }
    var primaryHex: Int { isDark ? 0xF5F5F7 : 0x1D1D1F }
    var secondaryHex: Int { isStrong ? (isDark ? 0xDCDCE0 : 0x3A3A3E) : isDark ? 0xB8B8BE : 0x5C5C61 }
    var echoHex: Int { isStrong ? (isDark ? 0x8E8E93 : 0x86868B) : isDark ? 0x5C5C63 : 0xC4C4CA }

    var fill: Color { Color(hex: fillHex).opacity(isStrong ? 1 : Self.fillOpacity) }
    var primary: Color { Color(hex: primaryHex) }
    var secondary: Color { Color(hex: secondaryHex) }
    var echo: Color { Color(hex: echoHex) }
    var dot: Color { Color(hex: 0xFF3B30) }
    var chip: Color { isDark ? .white.opacity(0.16) : .black.opacity(0.08) }
    var border: Color { isStrong ? secondary : isDark ? .white.opacity(0.16) : .black.opacity(0.1) }
    var shadow: Color { .black.opacity(isDark ? 0.35 : 0.18) }
}

extension EnvironmentValues {
    /// For tests, because the setting of the system can only be read.
    @Entry var boxReducesMotion: Bool?
}

private extension Color {
    init(hex: Int) { self.init(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255) }
}

private extension AnyTransition {
    /// What takes the place of something else waits until that is gone.
    static func late(_ delay: Double) -> AnyTransition {
        .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.14).delay(delay)), removal: .opacity.animation(.easeOut(duration: 0.1)))
    }
}

private extension Animation {
    static func smooth(_ seconds: Double) -> Animation { .timingCurve(1.0 / 3, 0, 2.0 / 3, 1, duration: seconds) }
    /// Still moving when it arrives, so that the line and the tail visibly meet.
    static func meet(_ seconds: Double) -> Animation { .timingCurve(1.0 / 3, 1.0 / 6, 2.0 / 3, 5.0 / 6, duration: seconds) }
}

private extension BoxMotion {
    var animation: Animation { moving.delay(delay) }
    private var moving: Animation {
        switch curve {
        case .spring: return .spring(response: seconds, dampingFraction: 1)
        case .easeOut: return .easeOut(duration: seconds)
        case .easeIn: return .easeIn(duration: seconds)
        case .smooth: return .smooth(seconds)
        case .linear: return .linear(duration: seconds)
        case .fade: return .easeInOut(duration: seconds)
        }
    }
}

private extension Alignment {
    init(_ corner: BoxCorner) { self.init(horizontal: corner.isLeft ? .leading : .trailing, vertical: corner.isTop ? .top : .bottom) }
}

private extension UnitPoint {
    init(_ corner: BoxCorner) { self.init(x: corner.isLeft ? 0 : 1, y: corner.isTop ? 0 : 1) }
}
