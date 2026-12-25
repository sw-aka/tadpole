import Combine
import Foundation

/// Makes the Dictation key (the microphone, F5 on most MacBooks) send F13.
@MainActor
public final class DictationKey: ObservableObject {
    public enum State: Equatable, Sendable {
        /// The key does what macOS gives it.
        case off
        /// Tadpole made it send F13.
        case on
        /// Something else already makes it send F13. Tadpole uses that and never changes it.
        case onByOthers
        /// Something else gives the key another meaning. Tadpole does not change that.
        case taken
        case failed(String)
    }

    @Published public private(set) var state = State.off

    static let label = "com.alldeploy.tadpole.dictation-key"
    /// Holds the start of the Mac in which Tadpole last made the mapping. macOS forgets mappings at a restart, so one
    /// that is there after a restart without Tadpole having made it again belongs to something else.
    static let ownedKey = "dictationKeyOwnedSince"

    private let defaults: UserDefaults
    private let agent: URL
    private let executable: URL?
    private let session: String
    private let mapping: KeyMapping
    private var last: Task<Void, Never>?

    public convenience init() {
        self.init(
            defaults: .standard,
            agents: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true),
            executable: Bundle.main.executableURL, session: Self.bootSession(), run: KeyMapping.hidutil)
    }

    public init(preview state: State) {
        defaults = UserDefaults(); agent = URL(fileURLWithPath: "/dev/null"); executable = nil; session = ""
        mapping = KeyMapping { _ in throw Failure("This is a preview.") }
        self.state = state
    }

    /// `agents` is the LaunchAgents folder, `run` runs hidutil with these arguments and returns what it prints.
    init(defaults: UserDefaults, agents: URL, executable: URL?, session: String, run: @escaping KeyMapping.Runner) {
        self.defaults = defaults; self.executable = executable; self.session = session
        agent = agents.appendingPathComponent(Self.label + ".plist")
        mapping = KeyMapping(run: run)
    }

    /// Looks at the real state. Makes our own mapping again if it is missing, and repairs the agent if the app moved.
    public func refresh() async { await inTurn { try await self.update(turningOn: false) } }

    public func turnOn() async { await inTurn { try await self.update(turningOn: true) } }

    public func turnOff() async {
        await inTurn {
            let current = try await self.mapping.read()
            guard self.owned == self.session, current.key != .free, current.key != .other else {
                // Nothing on the keyboard is ours. Forgetting it is all there is to do.
                self.forget()
                return try await self.update(turningOn: false)
            }
            guard let others = current.others else {
                self.forget()
                throw Failure("Another tool changed the keys of one device. The Dictation key goes back to normal when you restart your Mac.")
            }
            try await self.mapping.set(others)
            // It stays ours until it is gone, so that it can be tried again.
            guard ![.f13, .partlyF13].contains(try await self.mapping.read().key) else { throw Failure("macOS did not change the Dictation key back. Try again.") }
            self.forget()
            self.state = .off
        }
    }

    private var owned: String? { defaults.string(forKey: Self.ownedKey) }

    private func update(turningOn: Bool) async throws {
        // Read before `owned`: the agent and the app may both start at login, and each writes `owned` first.
        let current = try await mapping.read()
        let isOurs = owned != nil
        switch current.key {
        case .other:
            forget()
            state = .taken
        case .f13 where owned != session, .partlyF13 where owned != session:
            forget()
            state = .onByOthers
        case .f13:
            try repairAgent()
            state = .on
        case .free, .partlyF13:
            guard isOurs || turningOn else {
                forget()
                return state = .off
            }
            if !isOurs {
                do { try repairAgent() } catch {
                    forget()
                    throw error
                }
            }
            own()
            do { try await mapping.add(to: current) } catch {
                // While the key may still send F13 it stays ours, so that it can be turned off.
                if !isOurs, await mapping.undo(to: current) { forget() }
                throw error
            }
            if isOurs { try repairAgent() }
            state = .on
        }
    }

    /// One at a time: each one reads the mappings, thinks and writes.
    private func inTurn(_ work: @escaping @MainActor () async throws -> Void) async {
        let previous = last
        let task = Task {
            await previous?.value
            do { try await work() } catch { state = .failed(error.localizedDescription) }
        }
        last = task
        await task.value
    }

    private func own() {
        defaults.set(session, forKey: Self.ownedKey)
        // The other process, app or agent, has to see it before it sees the mapping.
        defaults.synchronize()
    }

    private func forget() {
        defaults.removeObject(forKey: Self.ownedKey)
        // If this fails, the agent runs at login and does nothing, because nothing is owned.
        try? FileManager.default.removeItem(at: agent)
    }

    /// Writes the agent if it is not already right. It is never loaded here: it has nothing to do before the next login.
    private func repairAgent() throws {
        guard let executable else { throw Failure("Tadpole could not find its own file.") }
        let present = try? Data(contentsOf: agent)
        if Self.isTemporary(executable) {
            // A copy opened from a disk image must not break the agent of the installed one.
            if let present, let program = Self.program(of: present), FileManager.default.isExecutableFile(atPath: program) { return }
            throw Failure("Move Tadpole to the Applications folder and open it from there, then turn on the Dictation key again.")
        }
        let wanted = try PropertyListSerialization.data(fromPropertyList: [
            "Label": Self.label,
            "ProgramArguments": [executable.path, "--apply-dictation-key"],
            "RunAtLoad": true,
            // System Settings lists it under Tadpole then.
            "AssociatedBundleIdentifiers": ["com.alldeploy.tadpole"],
        ] as [String: Any], format: .xml, options: 0)
        guard present != wanted else { return }
        do {
            try FileManager.default.createDirectory(at: agent.deletingLastPathComponent(), withIntermediateDirectories: true)
            try wanted.write(to: agent, options: .atomic)
        } catch {
            throw Failure("Tadpole could not save the setting for the next login: \(error.localizedDescription)")
        }
    }

    private static func program(of agent: Data) -> String? {
        let list = try? PropertyListSerialization.propertyList(from: agent, format: nil) as? [String: Any]
        return (list?["ProgramArguments"] as? [String])?.first
    }

    /// Whether macOS runs the app from a place that is gone later: a disk image, or the hidden copy it makes of a
    /// downloaded app that was not moved.
    static func isTemporary(_ url: URL) -> Bool {
        url.path.contains("/AppTranslocation/") || url.path.hasPrefix("/Volumes/")
    }

    private static func bootSession() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return "unknown" }
        var text = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &text, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: text.prefix { $0 != 0 }, as: UTF8.self)
    }

    struct Failure: LocalizedError {
        var errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }
}
