import Foundation

/// Reads and writes the key mappings of the Mac with hidutil.
struct KeyMapping: Sendable {
    typealias Runner = @Sendable (_ arguments: [String]) async throws -> String

    struct Pair: Hashable, Sendable {
        var source: UInt64
        var destination: UInt64
        static let dictationToF13 = Pair(source: 0xC_0000_00CF, destination: 0x7_0000_0068)
    }

    enum Key: Equatable, Sendable {
        case free, f13, other
        /// Only some keyboards send F13, for example because one was connected later.
        case partlyF13
    }

    struct Current: Equatable, Sendable {
        var key: Key
        /// All mappings except the one to F13. Nil if they were not made for all devices: hidutil can only be asked to
        /// set all keyboards, which would give one keyboard's mappings to the others.
        var others: [Pair]?
    }

    let run: Runner

    func read() async throws -> Current {
        let all = try Self.parse(await run(["property", "--get", "UserKeyMapping"]))
        guard !all.isEmpty else { throw Self.unreadable }
        // Mice and sensors are listed too.
        let ids = Set(try Self.parse(await run(["property", "--matching", #"{"PrimaryUsagePage":1,"PrimaryUsage":6}"#, "--get", "UserKeyMapping"])).keys)
        return Self.current(all, keyboards: ids)
    }

    /// Makes the Dictation key send F13 and keeps the rest.
    func add(to current: Current) async throws {
        guard let others = current.others else {
            throw DictationKey.Failure("Another tool changed keys on some of your keyboards or mice, so Tadpole left them alone. Use another shortcut.")
        }
        try await set(others + [.dictationToF13])
        // A virtual keyboard, as some tools and virtual machines make, can refuse it. The others are enough.
        guard [.f13, .partlyF13].contains(try await read().key) else {
            throw DictationKey.Failure("macOS did not change the Dictation key. Try again, or use another shortcut.")
        }
    }

    /// Puts back what was there before a failed `add`. False if the Dictation key may still send F13.
    func undo(to current: Current) async -> Bool {
        guard let others = current.others else { return true }
        do {
            try await set(others)
            return try await read().key == current.key
        } catch { return false }
    }

    func set(_ pairs: [Pair]) async throws {
        let list = pairs.map { #"{"HIDKeyboardModifierMappingSrc":\#($0.source),"HIDKeyboardModifierMappingDst":\#($0.destination)}"# }
        _ = try await run(["property", "--set", #"{"UserKeyMapping":[\#(list.joined(separator: ","))]}"#])
    }

    static func current(_ all: [String: [Pair]], keyboards ids: Set<String>) -> Current {
        var keyboards = all.filter { ids.contains($0.key) }
        if keyboards.isEmpty { keyboards = all }
        let ours = Pair.dictationToF13
        let destinations = keyboards.values.map { $0.first { $0.source == ours.source }?.destination }
        let key: Key = if destinations.contains(where: { $0 != nil && $0 != ours.destination }) { .other }
            else if !destinations.contains(ours.destination) { .free }
            else if destinations.contains(nil) { .partlyF13 }
            else { .f13 }

        // Of everything, not only of keyboards: a mouse can have a mapping of its own, which would be lost.
        let others = all.values.map { $0.filter { $0 != ours } }.filter { !$0.isEmpty }
        guard let first = others.first else { return Current(key: key, others: []) }
        let isOn = { (pairs: [Pair]) in pairs.contains { $0 != ours } }
        // A mapping made for all devices is on every keyboard and on nearly all of the many sensors too. One made for a
        // single keyboard can be on several entries, because a keyboard has more than one, or even on most, because
        // built-in keyboards and sensors share the same numbers. Where it is exactly where F13 is, Tadpole has set both.
        let isForAll = all.keys.contains("") || keyboards.values.allSatisfy(isOn) && others.count * 2 > all.count
            || all.values.allSatisfy { isOn($0) == $0.contains(ours) }
        guard Set(others.map(Set.init)).count == 1, isForAll else { return Current(key: key, others: nil) }
        return Current(key: key, others: first)
    }

    /// The mappings of each device by its registry id. Anything unexpected is an error, because what is not
    /// understood would be lost with the next change.
    static func parse(_ output: String) throws -> [String: [Pair]] {
        var values: [String: String] = [:]
        var id = ""
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("RegistryID") { continue }
            if let match = line.wholeMatch(of: #/([0-9a-fA-F]+)\s+UserKeyMapping\s+(.*)/#) {
                id = String(match.1)
                values[id] = String(match.2)
            } else {
                // Without a table it is one value for all devices.
                values[id, default: ""] += "\n" + line
            }
        }
        return try values.compactMapValues { text in
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return nil }
            if text == "(null)" { return [] }
            guard let list = try? PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [[String: String]] else { throw unreadable }
            return try list.map { entry in
                guard entry.count == 2, let source = entry["HIDKeyboardModifierMappingSrc"].flatMap({ UInt64($0) }),
                      let destination = entry["HIDKeyboardModifierMappingDst"].flatMap({ UInt64($0) }) else { throw unreadable }
                return Pair(source: source, destination: destination)
            }
        }
    }

    private static var unreadable: DictationKey.Failure { .init("Tadpole could not read the key mappings of this Mac, so it changed nothing.") }

    static let hidutil: Runner = { arguments in
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw DictationKey.Failure("macOS did not let Tadpole read or change the key mappings.") }
            return String(decoding: output, as: UTF8.self)
        }.value
    }
}
