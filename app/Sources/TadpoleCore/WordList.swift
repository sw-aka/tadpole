import Foundation

/// What Tadpole writes, and what it should be instead: names and brands. A plain replacement of whole words, in one pass.
/// The rules are in docs/design/standalone.md. Nothing here may be logged.
public struct WordList: Sendable {
    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: UUID
        /// As typed. What counts is without spaces at the ends.
        public var heard: String
        public var written: String

        public init(_ heard: String = "", _ written: String = "", id: UUID = UUID()) {
            self.id = id
            self.heard = heard
            self.written = written
        }

        public var isEmpty: Bool { clean(heard).isEmpty && clean(written).isEmpty }
    }

    /// Why an entry does nothing.
    public enum Problem: Equatable, Sendable {
        case incomplete, tooLong, noLetters, repeated

        public var message: String {
            switch self {
            case .incomplete: return "Needs both sides"
            case .tooLong: return "At most \(WordList.longest) characters on each side"
            case .noLetters: return "Needs a letter or a number on the left"
            case .repeated: return "Already in the list. The first one is used."
            }
        }
    }

    /// Characters on each side.
    public static let longest = 100

    /// Characters are too slow for the live words of a long dictation. An umlaut is one scalar here, see `scalars`.
    private typealias Text = [Unicode.Scalar]

    private struct Rule: Sendable {
        /// Folded, with single spaces.
        let heard: Text
        /// Nothing if the text is right as it is.
        let written: Text?
        /// Without a capital, so it can get one at the start of a sentence.
        var takesCapital = false
    }

    /// By the first letter, the longest first.
    private var rules: [Unicode.Scalar: [Rule]] = [:]

    public init(_ entries: [Entry] = []) {
        var known = Set<Text>(), kept: [Rule] = []
        for entry in entries where Self.problem(entry) == nil {
            let heard = Self.key(entry.heard), written = Self.scalars(clean(entry.written)), result = written.map(Self.fold)
            guard known.insert(heard).inserted else { continue }
            rules[heard[0], default: []].append(Rule(heard: heard, written: written, takesCapital: heard != result && !written.contains(where: \.properties.isUppercase)))
            // "New York" is not to become "New New York".
            if result.count > heard.count, Self.contains(result, heard) { kept.append(Rule(heard: result, written: nil)) }
        }
        for rule in kept where known.insert(rule.heard).inserted { rules[rule.heard[0], default: []].append(rule) }
        // With the same length they differ, so at most one of them fits.
        for first in rules.keys { rules[first]?.sort { $0.heard.count > $1.heard.count } }
    }

    /// The problems of a list, by entry.
    public static func problems(_ entries: [Entry]) -> [UUID: Problem] {
        var known = Set<Text>(), problems: [UUID: Problem] = [:]
        for entry in entries {
            if let problem = problem(entry) { problems[entry.id] = problem }
            else if !known.insert(key(entry.heard)).inserted { problems[entry.id] = .repeated }
        }
        return problems
    }

    private static func problem(_ entry: Entry) -> Problem? {
        let heard = clean(entry.heard), written = clean(entry.written)
        if heard.isEmpty || written.isEmpty { return .incomplete }
        if heard.count > longest || written.count > longest { return .tooLong }
        return heard.unicodeScalars.contains(where: isWord) ? nil : .noLetters
    }

    // MARK: Replacing

    public func apply(_ text: String) -> String {
        guard !rules.isEmpty else { return text }
        let original = Self.scalars(text), folded = original.map(Self.fold)
        var result = String.UnicodeScalarView(), copied = 0, position = 0
        while position < folded.count {
            guard Self.canStart(folded, position), let candidates = rules[folded[position]],
                  let (rule, end) = Self.first(candidates, folded, position) else { position += 1; continue }
            if let written = rule.written {
                result.append(contentsOf: original[copied..<position])
                if rule.takesCapital, original[position].properties.isUppercase, Self.startsSentence(folded, position) {
                    result.append(contentsOf: written[0].properties.uppercaseMapping.unicodeScalars)
                    result.append(contentsOf: written[1...])
                } else {
                    result.append(contentsOf: written)
                }
                copied = end
                if written.last == ".", end < folded.count, folded[end] == "." { copied += 1 }
            }
            position = max(end, copied)
        }
        guard copied > 0 else { return text }
        result.append(contentsOf: original[copied...])
        return String(result)
    }

    private static func first(_ rules: [Rule], _ text: Text, _ start: Int) -> (Rule, end: Int)? {
        for rule in rules {
            if let end = match(rule.heard, text, start), canEnd(text, end) { return (rule, end) }
        }
        return nil
    }

    /// Where the words end, if they are here.
    private static func match(_ words: Text, _ text: Text, _ start: Int) -> Int? {
        var position = start
        for scalar in words {
            guard position < text.count, text[position] == scalar else { return nil }
            position += 1
            if scalar == " " { while position < text.count, text[position] == " " { position += 1 } }
        }
        return position
    }

    private static func canStart(_ text: Text, _ start: Int) -> Bool {
        guard start > 0 else { return true }
        let before = text[start - 1]
        if before == " " { return true }
        return !isWord(before) && !(before == "'" && start > 1 && isWord(text[start - 2])) && !joins(text, start - 1)
    }

    private static func canEnd(_ text: Text, _ end: Int) -> Bool {
        guard end < text.count else { return true }
        let next = text[end]
        // "C" is not in "C++".
        if isWord(next) || (next == "+" || next == "#") && isWord(text[end - 1]) || joins(text, end) { return false }
        guard next == "'" else { return true }
        var ending = ""
        for scalar in text[(end + 1)...].prefix(3).prefix(while: isWord) { ending.unicodeScalars.append(scalar) }
        return ["", "s", "d", "m", "ll", "re", "ve"].contains(ending)
    }

    /// "example.com", "me@home", "3.5" and "1,000" are one word each.
    private static func joins(_ text: Text, _ position: Int) -> Bool {
        guard position > 0, position + 1 < text.count else { return false }
        let before = text[position - 1], after = text[position + 1]
        switch text[position] {
        case ".", "@", "_": return isWord(before) && isWord(after)
        case ",", ":": return ("0"..."9").contains(before) && ("0"..."9").contains(after)
        default: return false
        }
    }

    private static func startsSentence(_ text: Text, _ start: Int) -> Bool {
        let quiet: Text = [" ", "\"", "\u{201C}", "\u{2018}", "'", "("], ends: Text = [".", "!", "?", "\u{2026}"]
        return text[..<start].last { !quiet.contains($0) }.map(ends.contains) ?? true
    }

    private static func contains(_ text: Text, _ words: Text) -> Bool {
        text.indices.contains { canStart(text, $0) && match(words, text, $0).map { canEnd(text, $0) } == true }
    }

    // MARK: Characters

    private static func key(_ heard: String) -> Text {
        let folded = scalars(clean(heard)).map(fold), ignored: Text = [".", ",", "!", "?", ";", ":", "\u{2026}", " "]
        return Array(folded[...(folded.lastIndex { !ignored.contains($0) } ?? folded.endIndex - 1)])
    }

    /// The two ways to store an umlaut become one.
    private static func scalars(_ text: String) -> Text {
        Array((text.utf8.allSatisfy { $0 < 0x80 } ? text : text.precomposedStringWithCanonicalMapping).unicodeScalars)
    }

    /// Also an accent that has no letter of its own, because it belongs to the one before it.
    private static func isWord(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
        case ..<0x80: return false
        default:
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber, .letterNumber, .otherNumber,
                 .nonspacingMark, .spacingMark, .enclosingMark: return true
            default: return false
            }
        }
    }

    /// Lower case, one kind of space and one kind of apostrophe.
    private static func fold(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        switch scalar.value {
        case 0x41...0x5A: return Unicode.Scalar(UInt8(scalar.value) + 32)
        case 0x09...0x0D: return " "
        case ..<0x80: return scalar
        case 0x2019: return "'"
        default:
            if scalar.properties.isWhitespace { return " " }
            let lower = scalar.properties.lowercaseMapping.unicodeScalars
            return lower.count == 1 ? lower.first! : scalar
        }
    }
}

/// One line, without spaces at the ends or two in a row.
private func clean(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : $0 }))
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

// MARK: Settings

extension WordList {
    /// Skips what it does not understand, so one bad entry does not cost the others.
    public static func load(_ stored: Any?) -> [Entry] {
        (stored as? [Any] ?? []).compactMap {
            guard let pair = $0 as? [String: Any], let heard = pair["heard"] as? String, let written = pair["written"] as? String else { return nil }
            let entry = Entry(heard, written)
            return entry.isEmpty ? nil : entry
        }
    }

    public static func stored(_ entries: [Entry]) -> [[String: String]] {
        entries.filter { !$0.isEmpty }.map { ["heard": $0.heard, "written": $0.written] }
    }
}
