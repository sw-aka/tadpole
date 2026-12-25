import Foundation
import os

private let log = Logger(subsystem: "com.alldeploy.tadpole", category: "helper")

/// The speech helper on this Mac: starts it, starts it again after a crash, and tells it what to share.
@MainActor
final class LocalServer {
    struct Timing {
        /// Waits before starting again after a crash; the last one repeats.
        var restart: [TimeInterval] = [0.5, 1, 2, 5, 15, 30]
        /// A helper that ran for this long was healthy, so the waits begin anew.
        var healthy: TimeInterval = 60
        /// How long it may take until it listens.
        var start: TimeInterval = 20
        /// How long it may take to say that it is there, after a connection was lost. Asked twice.
        var answer: TimeInterval = 5
        /// This many crashes in a row are shown.
        var shownCrashes = 3
    }

    struct Shared: Equatable {
        struct Address: Decodable, Equatable { var address: String; var ok: Bool; var message: String? }
        var port: Int
        var fingerprint: String
        var addresses: [Address]
    }

    /// Always the same one, also over restarts, so a dictation finds the helper again.
    let client = ServerClient(addresses: [], token: "", fingerprint: nil, missing: .notConfigured, isHelper: true)
    private(set) var state = Engines.LocalState.off { didSet { if state != oldValue { onState(state) } } }
    var onState: (Engines.LocalState) -> Void = { _ in }
    /// The answer to `share`, or why it did not work.
    var onShared: (Result<Shared, Failure>) -> Void = { _ in }

    private let helper: URL
    private let paths: Paths
    private let timing: Timing
    private var model: URL?
    private var process: HelperProcess?
    private var token = ""
    private var startedAt: TimeInterval = 0
    private var crashes = 0
    private var problem: String?
    private var openShares = 0
    private var next: Task<Void, Never>?
    private var isChecking = false

    init(helper: URL, paths: Paths, timing: Timing = Timing()) {
        self.helper = helper
        self.paths = paths
        self.timing = timing
        client.onLost = { [weak self] in Task { @MainActor in await self?.check() } }
    }

    func start(model: URL) {
        guard self.model == nil else { return }
        self.model = model
        crashes = 0
        launch()
    }

    func stop() async {
        model = nil
        next?.cancel()
        client.close(.notConfigured)
        let old = process
        process = nil
        state = .off
        await old?.stop()
        // One that had to be killed leaves uploads behind, and maybe none is started again.
        if process == nil { emptyTemp() }
    }

    func share(_ addresses: [String], port: Int, token: String) {
        openShares += 1
        send(["type": "share", "addresses": addresses, "port": port, "token": token, "identity": paths.sharing.path])
    }

    func unshare() { send(["type": "unshare"]) }

    // MARK: The process

    private func launch() {
        guard let model else { return }
        emptyTemp()
        token = ShareCode.newToken()
        problem = nil
        openShares = 0
        startedAt = uptime()
        client.close(.helperNotReady)
        // A shown problem stays until it is solved.
        if case .failed = state {} else { state = .starting }
        // Callbacks of an earlier process do not count any more.
        weak var current: HelperProcess?
        let new = HelperProcess(helper, ["--controlled"], folder: paths.temp, onLine: { [weak self] line in
            guard let self, let process, process === current else { return }
            self.received(line)
        }, onExit: { [weak self] in
            guard let self, let process, process === current else { return }
            self.ended()
        })
        current = new
        process = new
        new.start()
        send(["type": "configure", "model": model.path, "token": token, "settings": paths.speechSettings.path, "temp": paths.temp.path])
        next = Task { [timing] in
            try? await Task.sleep(for: .seconds(timing.start))
            guard !Task.isCancelled, process === new else { return }
            log.error("the speech helper does not answer")
            new.kill()
        }
    }

    /// One that hangs still has its port and never ends by itself. The recordings are safe: they are sent again.
    private func check() async {
        guard !isChecking, state == .running, let process else { return }
        isChecking = true
        defer { isChecking = false }
        // Twice, because the Mac may have slept during the first one.
        for attempt in 1...2 {
            if attempt == 2 { try? await Task.sleep(for: .seconds(min(1, timing.answer))) }
            let health = try? await client.find(timeout: timing.answer)
            if health != nil { return }
        }
        guard self.process === process, state == .running else { return }
        log.error("the speech helper hangs")
        process.kill()
    }

    private func send(_ message: [String: Any]) {
        guard let process, let data = try? JSONSerialization.data(withJSONObject: message, options: .withoutEscapingSlashes) else { return }
        process.send(data)
    }

    private struct Line: Decodable {
        var type: String
        var port: Int?
        var fingerprint: String?
        var addresses: [Shared.Address]?
        var message: String?
    }

    private func received(_ data: Data) {
        guard let line = try? JSONDecoder().decode(Line.self, from: data) else { return log.error("unreadable line from the speech helper") }
        switch line.type {
        case "listening":
            guard let port = line.port, (1...65535).contains(port) else { return }
            next?.cancel()
            client.move(to: port, token: token)
            state = .running
        case "sharing":
            openShares = max(0, openShares - 1)
            // An answer to an older request would only be shown for a moment.
            guard openShares == 0, let port = line.port, let fingerprint = line.fingerprint, let addresses = line.addresses else { return }
            onShared(.success(Shared(port: port, fingerprint: fingerprint, addresses: addresses)))
        case "error":
            let message = line.message ?? "The speech helper reported an error."
            if openShares > 0 {
                openShares -= 1
                onShared(.failure(.local(message)))
            } else {
                problem = message
            }
        default: break
        }
    }

    private func ended() {
        process = nil
        next?.cancel()
        guard model != nil else { return }
        client.close(.helperNotReady)
        if uptime() - startedAt >= timing.healthy { crashes = 0 }
        crashes += 1
        log.error("the speech helper ended, \(self.crashes) in a row")
        if let problem {
            state = .failed(problem)
        } else if !FileManager.default.isExecutableFile(atPath: helper.path) {
            state = .failed("The speech helper is missing. Install Tadpole again.")
        } else if crashes >= timing.shownCrashes {
            state = .failed("The speech helper keeps stopping. Tadpole tries it again from time to time.")
        } else {
            state = .starting
        }
        let wait = timing.restart[min(crashes, timing.restart.count) - 1]
        next = Task {
            try? await Task.sleep(for: .seconds(wait))
            if !Task.isCancelled { launch() }
        }
    }

    /// A crash leaves uploads behind that were being decoded. Not followed if the folder is a link.
    private func emptyTemp() {
        var info = stat()
        guard lstat(paths.temp.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: paths.temp.path)) ?? [] {
            try? FileManager.default.removeItem(at: paths.temp.appendingPathComponent(name))
        }
    }
}
