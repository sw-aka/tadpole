import Foundation

/// Breaks text into lines, counted from its start, so that new words never move the lines before them.
/// Meant for text that grows and is corrected near its end: only the lines from the first change on are
/// worked out again, which keeps even an hour of text cheap.
public struct LineBreaker {
    public struct Word: Equatable, Sendable {
        public let text: String
        /// Where it starts in its line.
        public let x: CGFloat
    }

    public struct Line: Equatable, Sendable, Identifiable {
        /// Position in the whole text, from 0.
        public let id: Int
        public let words: [Word]
        public var text: String { words.map(\.text).joined(separator: " ") }
    }

    /// The last lines: the two that are visible and the one that slides out above them.
    public private(set) var last: [Line] = []
    /// How many lines stay as they are, whatever happens after them. For tests.
    private(set) var untouched = 0

    private static let kept = 3
    private let width: CGFloat
    private let measure: (String) -> CGFloat
    private var bytes: [UInt8] = []
    /// Where each line starts in `bytes`.
    private var starts: [Int] = []

    public init(width: CGFloat, measure: @escaping (String) -> CGFloat) {
        self.width = width
        self.measure = measure
    }

    public static func lines(_ text: String, width: CGFloat, measure: @escaping (String) -> CGFloat) -> [String] {
        var breaker = LineBreaker(width: width, measure: measure)
        breaker.bytes = Array(text.utf8)
        return breaker.breakLines(from: 0).map(\.text)
    }

    public mutating func update(_ text: String) {
        let new = Array(text.utf8)
        let limit = min(new.count, bytes.count)
        var word = 0
        while word < limit, new[word] == bytes[word] { word += 1 }
        if word == new.count, word == bytes.count { return }
        // The whole word changes, and it may now fit into the line before it.
        while word > 0, !Self.isSpace(new[word - 1]) { word -= 1 }
        while let start = starts.last, start >= word { starts.removeLast() }
        // Some lines before that, only because `last` needs them.
        let first = max(0, starts.count - Self.kept)
        let from = starts.isEmpty ? 0 : starts[first]
        starts.removeSubrange(first...)
        untouched = first
        bytes = new
        last = breakLines(from: from).suffix(Self.kept)
    }

    private mutating func breakLines(from offset: Int) -> [Line] {
        let space = measure(" ")
        var lines: [Line] = [], words: [Word] = [], x: CGFloat = 0
        func close() {
            guard !words.isEmpty else { return }
            lines.append(Line(id: starts.count - 1, words: words))
            words = []
            x = 0
        }
        func add(_ text: String, _ width: CGFloat, at start: Int) {
            if words.isEmpty { starts.append(start) }
            words.append(Word(text: text, x: x))
            x += width + space
        }
        var position = offset
        while position < bytes.count {
            guard !Self.isSpace(bytes[position]) else { position += 1; continue }
            var end = position
            while end < bytes.count, !Self.isSpace(bytes[end]) { end += 1 }
            var word = String(decoding: bytes[position..<end], as: UTF8.self)[...]
            var length = measure(String(word))
            if x + length > width { close() }
            // Wider than a whole line, such as a long address.
            while length > width, word.count > 1 {
                var count = 1
                while count < word.count - 1, measure(String(word.prefix(count + 1))) <= width { count += 1 }
                let part = word.prefix(count)
                add(String(part), width, at: position)
                close()
                position += part.utf8.count
                word = word.dropFirst(count)
                length = measure(String(word))
            }
            add(String(word), length, at: position)
            position = end
        }
        close()
        return lines
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
}
