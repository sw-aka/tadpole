import Combine
import Foundation
import Network
import SystemConfiguration

/// Where speech becomes text: this Mac, or another one. The UI only talks to this and to `models`.
@MainActor
public final class Engines: ObservableObject {
    public enum Place: String, Sendable { case thisMac, server }

    /// The speech helper on this Mac.
    public enum LocalState: Equatable, Sendable {
        /// There is no model, so nothing to run.
        case off
        case starting, running
        case failed(String)
    }

    /// How far the chosen place is from turning speech into text.
    public enum Speech: Sendable {
        case missing
        /// The download has stopped, and only the user can continue it.
        case stopped
        /// The download goes on.
        case onItsWay
        case ready
    }

    public enum ServerState: Equatable, Sendable {
        case unknown, checking, connected
        case failed(Failure)
    }

    public struct SharedAddress: Equatable, Sendable, Identifiable {
        public enum Network: String, Sendable { case tailscale = "Tailscale", meshnet = "Meshnet", local = "Local network" }
        public var address: String
        public var network: Network
        /// Why this address does not work.
        public var problem: String?
        /// The helper has not answered yet.
        public var isStarting: Bool
        public var id: String { address }
        public init(address: String, network: Network, problem: String? = nil, isStarting: Bool = false) {
            self.address = address
            self.network = network
            self.problem = problem
            self.isStarting = isStarting
        }
    }

    public enum SharingState: Equatable, Sendable {
        case off, starting
        /// Empty while there is no suitable network; starts by itself when there is one.
        case on([SharedAddress])
        case failed(String)
    }

    /// What only tests change.
    struct Options {
        var timing = LocalServer.Timing()
        var interfaces: () -> [PrivateNetwork.Interface] = PrivateNetwork.interfaces
        var ports = 8771...8779
        /// How long a dictation waits for the server before this Mac takes over.
        var probe: TimeInterval = 2
        /// Networks are looked at this often while sharing. Not every change of a tunnel is announced.
        var look: TimeInterval = 10
    }

    public let models: ModelStore
    @Published public private(set) var local = LocalState.off
    @Published public private(set) var server: RemoteServer?
    @Published public private(set) var serverState = ServerState.unknown
    /// Which one is used. `nil` while there is neither.
    @Published public private(set) var preferred: Place? { didSet { updateSpeech() } }
    @Published public private(set) var speech = Speech.missing
    @Published public private(set) var sharing = SharingState.off
    @Published public private(set) var sharesOnLocalNetwork = false
    /// The code for other devices while sharing is on and has an address.
    @Published public private(set) var shareCode: String?
    /// Other devices may have a code, also while sharing is off or cannot work. Only a new one locks them out.
    @Published public private(set) var hasShareCode = false
    /// Minutes until an unused model leaves the memory of this Mac, 0 for never.
    @Published public private(set) var unloadMinutes = 15

    /// Everything behind the state. nil in previews, where nothing happens.
    private struct Parts {
        let paths: Paths, defaults: UserDefaults, options: Options, helper: LocalServer
        var token: FileTokenStore { FileTokenStore(paths.token) }
        var sharingToken: FileTokenStore { FileTokenStore(paths.sharing.appendingPathComponent("token")) }
    }
    private var parts: Parts?
    private var remote: ServerClient?
    private var bag = Set<AnyCancellable>()

    // Sharing
    private var wantsSharing = false
    private var watcher: NWPathMonitor?
    private var looking: Task<Void, Never>?
    private var sent: Request?
    private var answer: LocalServer.Shared?
    private struct Request: Equatable { var addresses: [SharedAddress]; var port: Int; var token: String }

    /// The helper inside the app.
    public nonisolated static var bundledHelper: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/tadpole-server") }

    /// Reads what was set up before, and starts the helper if the model is there. Needs the prepared folders of `paths`.
    public convenience init(models: ModelStore, paths: Paths, defaults: UserDefaults, helper: URL = Engines.bundledHelper) {
        self.init(models: models, paths: paths, defaults: defaults, helper: helper, options: Options())
    }

    init(models: ModelStore, paths: Paths, defaults: UserDefaults, helper: URL, options: Options) {
        self.models = models
        let parts = Parts(paths: paths, defaults: defaults, options: options, helper: LocalServer(helper: helper, paths: paths, timing: options.timing))
        self.parts = parts
        if let data = try? Data(contentsOf: paths.server), let saved = try? JSONDecoder().decode(RemoteServer.self, from: data), saved.isValid,
           let token = try? parts.token.read(), !token.isEmpty {
            server = saved
            remote = ServerClient(server: saved, token: token)
        }
        preferred = defaults.string(forKey: "preferredEngine").flatMap(Place.init)
        wantsSharing = defaults.bool(forKey: "sharesModel")
        sharesOnLocalNetwork = defaults.bool(forKey: "sharesOnLocalNetwork")
        unloadMinutes = min(max(defaults.object(forKey: "unloadMinutes") as? Int ?? 15, 0), 1440)
        updateHasShareCode()
        parts.helper.onState = { [weak self] in self?.helperChanged($0) }
        parts.helper.onShared = { [weak self] in self?.shared($0) }
        // `$state` tells the new value before it is in `state`.
        models.$state.map { _ in }.receive(on: DispatchQueue.main).sink { [weak self] in
            MainActor.assumeIsolated { self?.modelChanged() }
        }.store(in: &bag)
        modelChanged()
        if defaults.bool(forKey: "continuesDownload") {
            defaults.removeObject(forKey: "continuesDownload")
            models.download()
        }
    }

    /// For previews and pictures of the UI.
    public init(preview models: ModelStore, local: LocalState = .off, server: RemoteServer? = nil, serverState: ServerState = .unknown,
                preferred: Place? = nil, sharing: SharingState = .off, sharesOnLocalNetwork: Bool = false, shareCode: String? = nil) {
        self.models = models
        self.local = local
        self.server = server
        self.serverState = serverState
        self.preferred = preferred
        self.sharing = sharing
        self.sharesOnLocalNetwork = sharesOnLocalNetwork
        self.shareCode = shareCode
        hasShareCode = shareCode != nil
        updateSpeech()
    }

    private func updateSpeech() {
        let new: Speech
        if preferred == .server { new = .ready } else {
            switch models.state {
            case .missing: new = .missing
            case .paused, .failed: new = .stopped
            case .downloading, .checking: new = .onItsWay
            case .ready: new = .ready
            }
        }
        if speech != new { speech = new }
    }

    // MARK: This Mac or the server

    public func prefer(_ place: Place) {
        guard place == .server ? server != nil : models.isAdded else { return }
        choose(place)
    }

    /// The first one is chosen by itself, and one that is gone cannot stay chosen.
    private func updateChoice() {
        let places: [Place] = (models.isAdded ? [.thisMac] : []) + (server != nil ? [.server] : [])
        if let preferred, places.contains(preferred) { return }
        choose(places.first)
    }

    private func choose(_ place: Place?) {
        guard place != preferred else { return }
        preferred = place
        parts?.defaults.set(place?.rawValue, forKey: "preferredEngine")
    }

    private func modelChanged() {
        updateChoice()
        updateSpeech()
        if models.state == .ready { parts?.helper.start(model: models.file) } else if local != .off, let helper = parts?.helper {
            // The file is gone, so there is nothing to start again.
            Task { await helper.stop() }
        }
        updateSharing()
    }

    /// Stops the helper and deletes the model. Sharing ends too.
    public func deleteModel() async throws {
        guard let parts else { return }
        await setSharing(false)
        await parts.helper.stop()
        // If it could not be deleted, it goes on as before.
        defer { modelChanged() }
        try models.delete()
    }

    /// Minutes until the helper frees the memory of the model. Kept here too, because the helper only knows them while it runs.
    public func setUnloadMinutes(_ minutes: Int) async throws {
        guard let parts else { return }
        var minutes = min(max(minutes, 0), 1440)
        if local == .running { minutes = try await parts.helper.client.save(ServerSettings(idle_unload_minutes: minutes)).idle_unload_minutes }
        parts.defaults.set(minutes, forKey: "unloadMinutes")
        unloadMinutes = minutes
    }

    private func helperChanged(_ state: LocalState) {
        local = state
        sent = nil
        if case .failed = state { models.look() }
        if state == .running, let client = parts?.helper.client {
            Task { _ = try? await client.save(ServerSettings(idle_unload_minutes: unloadMinutes)) }
        }
        updateSharing()
    }

    /// Whether another device has something transcribed here.
    public func isServingOthers() async -> Bool {
        guard case .on(let addresses) = sharing, !addresses.isEmpty, let parts else { return false }
        return await parts.helper.client.isBusy()
    }

    /// Before the app quits. `continuesDownload`: the user did not end it, so the next start goes on with the download.
    public func stop(continuesDownload: Bool = false) async {
        switch models.state {
        case .downloading, .checking: if continuesDownload { parts?.defaults.set(true, forKey: "continuesDownload") }
        default: break
        }
        endLooking()
        await models.stop()
        await parts?.helper.stop()
    }

    // MARK: The server

    /// Checks the code and the connection first, and saves nothing if they do not work.
    public func connect(code: String) async throws {
        guard let parts else { return }
        let code = try ShareCode(code)
        guard code.fingerprint != answer?.fingerprint else { throw Failure.local("This is the code of this Mac. Use it on another one.") }
        let client = ServerClient(server: code.server, token: code.token)
        _ = try await client.test()
        let before = try parts.token.read()
        try parts.token.save(code.token)
        do {
            // Written as a whole, with the mode of new files.
            try Self.write(JSONEncoder().encode(code.server), to: parts.paths.server)
        } catch {
            try? parts.token.save(before)
            throw Failure(error)
        }
        remote = client
        server = code.server
        serverState = .connected
        // A download may have chosen this Mac, but it cannot do anything until it is done.
        if models.state != .ready { choose(.server) }
        updateChoice()
    }

    private static func write(_ data: Data, to url: URL) throws {
        let new = url.appendingPathExtension("new")
        try? FileManager.default.removeItem(at: new)
        guard FileManager.default.createFile(atPath: new.path, contents: data, attributes: [.posixPermissions: 0o600]), rename(new.path, url.path) == 0 else {
            throw Failure.local("Could not save the other Mac: \(String(cString: strerror(errno)))")
        }
    }

    /// Tries the saved server and updates `serverState`.
    public func checkServer() async {
        guard let remote else { return }
        serverState = .checking
        do {
            _ = try await remote.test()
            show(.connected, remote)
        } catch { show(.failed(Failure(error)), remote) }
    }

    private func show(_ state: ServerState, _ client: ServerClient) {
        if client === remote, serverState != state { serverState = state }
    }

    public func removeServer() async throws {
        guard let parts else { return }
        // Without the token, the rest is of no use to anybody.
        try parts.token.save("")
        guard unlink(parts.paths.server.path) == 0 || errno == ENOENT else {
            throw Failure.local("Could not remove the other Mac: \(String(cString: strerror(errno)))")
        }
        remote = nil
        server = nil
        serverState = .unknown
        updateChoice()
    }

    // MARK: Sharing

    public func setSharing(_ on: Bool) async {
        guard let parts, on != wantsSharing else { return }
        wantsSharing = on
        parts.defaults.set(on, forKey: "sharesModel")
        updateSharing()
    }

    public func setSharesOnLocalNetwork(_ on: Bool) async {
        guard let parts, on != sharesOnLocalNetwork else { return }
        sharesOnLocalNetwork = on
        parts.defaults.set(on, forKey: "sharesOnLocalNetwork")
        updateSharing()
    }

    /// Replaces the token. Devices that were connected have to be connected again.
    public func renewShareCode() async throws {
        guard let parts else { return }
        try parts.sharingToken.save(ShareCode.newToken())
        updateHasShareCode()
        shareCode = nil
        updateSharing()
        showSharing()
    }

    /// One that cannot be read may still be in use by other devices.
    private func updateHasShareCode() { hasShareCode = (try? parts?.sharingToken.read()) != "" }

    /// Tells the helper what to share, if that has changed.
    private func updateSharing() {
        guard let parts else { return }
        guard wantsSharing else {
            endLooking()
            if sent != nil { parts.helper.unshare() }
            (sent, answer) = (nil, nil)
            return showSharing()
        }
        guard models.state == .ready else {
            endLooking()
            (sent, answer) = (nil, nil)
            return show(.failed("Sharing needs the speech model on this Mac."))
        }
        beginLooking()
        guard local == .running else {
            if case .failed(let message) = local { show(.failed(message)) } else { showStarting() }
            return
        }
        let addresses = PrivateNetwork.shared(parts.options.interfaces(), withLocal: sharesOnLocalNetwork)
        guard !addresses.isEmpty else {
            if sent?.addresses.isEmpty == false { parts.helper.unshare() }
            (sent, answer) = (nil, nil)
            return show(.on([]))
        }
        do {
            var token = try parts.sharingToken.read()
            if !ShareCode.isHex(token) {
                token = ShareCode.newToken()
                try parts.sharingToken.save(token)
                updateHasShareCode()
            }
            let request = Request(addresses: addresses, port: port(for: addresses), token: token)
            // One that failed may work by now, for example when its network was not quite ready.
            guard request != sent || answer?.addresses.contains(where: { !$0.ok }) == true else { return }
            sent = request
            showStarting()
            parts.helper.share(addresses.map(\.address), port: request.port, token: token)
        } catch {
            // What the page says must be true: the helper would go on with the old code.
            if sent != nil { parts.helper.unshare() }
            (sent, answer) = (nil, nil)
            show(.failed(Failure(error).message))
        }
    }

    /// Stays the same once it has worked, because it is in the codes that other devices use.
    private func port(for addresses: [SharedAddress]) -> Int {
        guard let parts else { return 0 }
        if let saved = parts.defaults.object(forKey: "sharingPort") as? Int, (1...65535).contains(saved) { return saved }
        if let sent { return sent.port }
        return parts.options.ports.first { port in !addresses.contains { PrivateNetwork.isTaken($0.address, port: port) } } ?? parts.options.ports.lowerBound
    }

    private func shared(_ result: Result<LocalServer.Shared, Failure>) {
        guard wantsSharing, sent != nil else { return }
        switch result {
        case .success(let shared):
            answer = shared
            if shared.addresses.contains(where: \.ok) { parts?.defaults.set(shared.port, forKey: "sharingPort") }
            showSharing()
        case .failure(let failure):
            // Forgotten, so the next look tries it again.
            (sent, answer) = (nil, nil)
            show(.failed(failure.message))
        }
    }

    /// Only real changes, because this also runs with every step of a download.
    private func show(_ state: SharingState, code: String? = nil) {
        if sharing != state { sharing = state }
        if shareCode != code { shareCode = code }
    }

    /// What is on already stays on the page until something else is known.
    private func showStarting() {
        if case .on(let addresses) = sharing, !addresses.isEmpty { return }
        show(.starting)
    }

    private func showSharing() {
        guard wantsSharing else { return show(.off) }
        guard let sent, let answer else { return }
        let addresses = sent.addresses.map { address in
            var address = address
            guard let result = answer.addresses.first(where: { $0.address == address.address }) else {
                address.isStarting = true
                return address
            }
            address.problem = result.ok ? nil : result.message ?? "This address does not work."
            return address
        }
        let good = addresses.filter { $0.problem == nil && !$0.isStarting }.prefix(16).map(\.address)
        let name = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
        let code = good.isEmpty ? nil : ShareCode(name: name, addresses: good, port: answer.port, token: sent.token, fingerprint: answer.fingerprint).text
        show(.on(addresses), code: code)
    }

    private func beginLooking() {
        guard looking == nil, let parts else { return }
        let watcher = NWPathMonitor()
        watcher.pathUpdateHandler = { [weak self] _ in Task { @MainActor in self?.updateSharing() } }
        watcher.start(queue: DispatchQueue(label: "tadpole.networks"))
        self.watcher = watcher
        looking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(parts.options.look))
                if !Task.isCancelled { self?.updateSharing() }
            }
        }
    }

    private func endLooking() {
        watcher?.cancel()
        watcher = nil
        looking?.cancel()
        looking = nil
    }
}

extension Engines: Connection {
    public func route() async throws -> Route {
        guard let parts else { throw Failure.notConfigured }
        guard preferred == .server, let remote else {
            guard models.state == .ready else { throw Failure.notConfigured }
            return Route(parts.helper.client)
        }
        // Without a stand-in there is nothing to decide. The dictation tries to connect for as long as it runs.
        guard let mac = standIn() else { return Route(remote) }
        do {
            _ = try await remote.find(timeout: parts.options.probe)
            show(.connected, remote)
            return Route(remote)
        } catch {
            let failure = Failure(error)
            guard failure.isAway else { return Route(remote) }
            show(.failed(failure), remote)
            return Route(mac, isStandIn: true)
        }
    }

    public func standIn() -> ServerClient? {
        guard let parts, models.state == .ready else { return nil }
        if case .failed = local { return nil }
        return parts.helper.client
    }
}
