import Combine
import Foundation

public enum BoxCorner: String, CaseIterable, Sendable {
    case topLeft, topRight, bottomLeft, bottomRight
    public var isLeft: Bool { self == .topLeft || self == .bottomLeft }
    public var isTop: Bool { self == .topLeft || self == .topRight }
    public var title: String {
        switch self {
        case .topLeft: return "Top left"
        case .topRight: return "Top right"
        case .bottomLeft: return "Bottom left"
        case .bottomRight: return "Bottom right"
        }
    }
}

public enum MicrophoneChoice: Equatable, Hashable, Sendable {
    case builtIn, systemDefault, device(String)

    public var stored: String {
        switch self {
        case .builtIn: return "built-in"
        case .systemDefault: return "system"
        case .device(let uid): return "uid:" + uid
        }
    }

    public init(stored: String) {
        if stored == "system" { self = .systemDefault }
        else if stored.hasPrefix("uid:") { self = .device(String(stored.dropFirst(4))) }
        else { self = .builtIn }
    }
}

/// A key with optional modifiers, in Carbon's numbering.
public struct HotKey: Equatable, Codable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt32
    public init(keyCode: UInt32, modifiers: UInt32 = 0) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
    /// Control+Option+Space.
    public static let standard = HotKey(keyCode: 0x31, modifiers: 0x1800)
    public static let f13 = HotKey(keyCode: 0x69)
    public static let escape = HotKey(keyCode: 0x35)
}

@MainActor
public final class AppSettings: ObservableObject {
    private let defaults: UserDefaults

    @Published public var microphone: MicrophoneChoice { didSet { defaults.set(microphone.stored, forKey: "microphone") } }
    @Published public var corner: BoxCorner { didSet { defaults.set(corner.rawValue, forKey: "boxCorner") } }
    /// The live words in the box. Without them it stays small.
    @Published public var showsWords: Bool { didSet { defaults.set(showsWords, forKey: "showWords") } }
    /// How long the box offers a text that was not pasted.
    @Published public var copySeconds: Int { didSet { defaults.set(copySeconds, forKey: "copySeconds") } }
    @Published public var sounds: Bool { didSet { defaults.set(sounds, forKey: "sounds") } }
    @Published public var hotKey: HotKey { didSet { defaults.set(try? JSONEncoder().encode(hotKey), forKey: "hotKey") } }
    /// Whether letting go of the shortcut ends the recording after it was held. See `HoldToTalk`.
    @Published public var holdToTalk: Bool { didSet { defaults.set(holdToTalk, forKey: "holdToTalk") } }
    /// The one before the Dictation key was chosen.
    public var earlierHotKey: HotKey { didSet { defaults.set(try? JSONEncoder().encode(earlierHotKey), forKey: "earlierHotKey") } }
    @Published public var retention: Retention {
        didSet {
            defaults.set(retention.textDays, forKey: "textDays")
            defaults.set(retention.audioHours, forKey: "audioHours")
        }
    }

    /// Names and brands, as typed. Never log them.
    @Published public var words: [WordList.Entry] {
        didSet {
            defaults.set(WordList.stored(words), forKey: "words")
            preparedWords = nil
        }
    }
    private var preparedWords: WordList?
    /// Ready to use. Kept, because the live words need it all the time.
    public var wordList: WordList {
        if let preparedWords { return preparedWords }
        let list = WordList(words)
        preparedWords = list
        return list
    }

    public static let copySeconds = 2...60
    public static let textDays = 1...365
    public static let audioHours = 1...720

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        microphone = MicrophoneChoice(stored: defaults.string(forKey: "microphone") ?? "")
        corner = BoxCorner(rawValue: defaults.string(forKey: "boxCorner") ?? "") ?? .bottomRight
        showsWords = defaults.object(forKey: "showWords") as? Bool ?? true
        let copy = defaults.object(forKey: "copySeconds") as? Int ?? 4
        copySeconds = min(max(copy, Self.copySeconds.lowerBound), Self.copySeconds.upperBound)
        sounds = defaults.object(forKey: "sounds") as? Bool ?? true
        hotKey = defaults.data(forKey: "hotKey").flatMap { try? JSONDecoder().decode(HotKey.self, from: $0) } ?? .standard
        earlierHotKey = defaults.data(forKey: "earlierHotKey").flatMap { try? JSONDecoder().decode(HotKey.self, from: $0) } ?? .standard
        holdToTalk = defaults.bool(forKey: "holdToTalk")
        words = WordList.load(defaults.object(forKey: "words"))
        let days = defaults.object(forKey: "textDays") as? Int ?? 7
        let hours = defaults.object(forKey: "audioHours") as? Int ?? 24
        retention = Retention(textDays: min(max(days, Self.textDays.lowerBound), Self.textDays.upperBound),
                              audioHours: min(max(hours, Self.audioHours.lowerBound), Self.audioHours.upperBound))
    }
}
