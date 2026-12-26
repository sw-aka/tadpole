import CryptoKit
import Foundation
import Network

public struct ServerAddress: Equatable, Sendable {
    public var host: String
    public var port: Int

    /// This Mac. The only address that plain HTTP is allowed to.
    static let loopback = "127.0.0.1"

    init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    /// Accepts `host:port`, a URL, or a plain host with `port`. A port in the text wins.
    public init?(_ text: String, port: Int? = nil) {
        var host = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var port = port
        if let scheme = host.range(of: "://") { host = String(host[scheme.upperBound...]) }
        if let slash = host.firstIndex(of: "/") { host = String(host[..<slash]) }
        if host.hasPrefix("[") {
            guard let end = host.firstIndex(of: "]") else { return nil }
            let rest = host[host.index(after: end)...]
            if rest.hasPrefix(":") {
                guard let parsed = Int(rest.dropFirst()) else { return nil }
                port = parsed
            }
            host = String(host[host.index(after: host.startIndex)..<end])
        } else if host.filter({ $0 == ":" }).count == 1, let colon = host.firstIndex(of: ":") {
            guard let parsed = Int(host[host.index(after: colon)...]) else { return nil }
            port = parsed
            host = String(host[..<colon])
        }
        guard let port, !host.isEmpty, (1...65535).contains(port), !host.contains(where: { $0.isWhitespace || "@?#".contains($0) }) else { return nil }
        self.host = host
        self.port = port
    }

    func url(_ scheme: String, _ path: String) -> URL? {
        URL(string: "\(scheme)://\(host.contains(":") ? "[\(host)]" : host):\(port)\(path)")
    }
}

public struct ServerHealth: Decodable, Equatable, Sendable {
    public var status: String
    public var `protocol`: Int
    public var model: String
    public var loaded: Bool
    /// Somebody dictates or has a file transcribed. Only told to those with the token. Older servers do not know it.
    public var busy: Bool?
}

public struct ServerSettings: Codable, Equatable, Sendable {
    public var idle_unload_minutes: Int
    public init(idle_unload_minutes: Int) { self.idle_unload_minutes = idle_unload_minutes }
}

/// HTTP side of the protocol, for one server. Plain only to this Mac. Other devices always get TLS, and nothing
/// before their certificate is the one from the code.
public final class ServerClient: @unchecked Sendable {
    private let lock = NSLock()
    /// In the order to try them. The helper on this Mac gets another port and token at each start.
    private var addresses: [ServerAddress]
    private var token: String
    /// Why there is no address at the moment.
    private var missing: Failure?
    /// Where the server answered last.
    private var found: ServerAddress?
    private let guardian: Guardian
    /// The helper on this Mac, not another device.
    let isHelper: Bool
    /// A connection ended before its work was done. Set once, before the first request.
    var onLost: @Sendable () -> Void = {}
    let session: URLSession

    init(addresses: [ServerAddress], token: String, fingerprint: String?, missing: Failure? = nil, isHelper: Bool = false) {
        self.isHelper = isHelper
        self.addresses = addresses
        self.token = token
        self.missing = missing
        guardian = Guardian(fingerprint: fingerprint?.lowercased())
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv13
        session = URLSession(configuration: configuration, delegate: guardian, delegateQueue: nil)
    }

    /// Without a fingerprint, only 127.0.0.1 works.
    public convenience init(address: ServerAddress, token: String, fingerprint: String? = nil) {
        self.init(addresses: [address], token: token, fingerprint: fingerprint)
    }

    public convenience init(server: RemoteServer, token: String) {
        self.init(addresses: server.addresses.map { ServerAddress(host: $0, port: server.port) }, token: token, fingerprint: server.fingerprint)
    }

    deinit { session.finishTasksAndInvalidate() }

    /// For the helper on this Mac: where it is now, or why it is not there.
    func move(to port: Int, token: String) {
        lock.withLock { (addresses, self.token, missing, found) = ([ServerAddress(host: ServerAddress.loopback, port: port)], token, nil, nil) }
    }
    func close(_ reason: Failure) { lock.withLock { (addresses, token, missing, found) = ([], "", reason, nil) } }

    func request(_ path: String, method: String = "GET", timeout: TimeInterval = 5, isSocket: Bool = false) throws -> URLRequest {
        let (address, token, missing) = lock.withLock { (found ?? addresses.first, token, missing) }
        guard let address else { throw missing ?? Failure.notConfigured }
        var request = try request(path, at: address, timeout: timeout, isSocket: isSocket)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Without the token.
    private func request(_ path: String, at address: ServerAddress, timeout: TimeInterval, isSocket: Bool = false) throws -> URLRequest {
        let isSecure = guardian.fingerprint != nil
        // The app allows plain connections in its Info.plist, because macOS otherwise refuses certificates without an authority.
        guard isSecure || address.host == ServerAddress.loopback else { throw Failure.insecureBlocked }
        guard let url = address.url((isSocket ? "ws" : "http") + (isSecure ? "s" : ""), path) else { throw Failure.hostNotFound }
        return URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
    }

    /// What went wrong with a request. A rejected certificate looks like a cancelled request.
    func failure(_ error: Error, _ url: URL? = nil) -> Failure {
        let failure = Failure(error)
        // It has a new port and token after each start, and there is nothing the user could do on another Mac.
        if isHelper, [.refused, .unreachable, .hostNotFound, .wrongToken, .notOurServer].contains(failure) { return .helperNotReady }
        if failure == .cancelled, !Task.isCancelled, let host = url?.host, guardian.rejected(host, url?.port) { return .wrongCertificate }
        return failure
    }

    // MARK: Finding the server

    /// Asks all addresses and stays with the first that answers. Later ones start a little later, so the order counts,
    /// but one that never answers does not hold up the others.
    @discardableResult
    public func find(timeout: TimeInterval = 5) async throws -> ServerHealth {
        let (addresses, missing) = lock.withLock { (addresses, missing) }
        guard !addresses.isEmpty else { throw missing ?? Failure.notConfigured }
        let end = uptime() + timeout
        return try await withThrowingTaskGroup(of: (Int, Result<ServerHealth, Failure>).self) { group in
            for (index, address) in addresses.enumerated() {
                group.addTask {
                    if index > 0 { try await Task.sleep(for: .seconds(min(0.2 * Double(index), timeout / 2))) }
                    do { return (index, .success(try await self.health(at: address, timeout: max(end - uptime(), 0.1)))) } catch {
                        let failure = Failure(error)
                        return (index, .failure(self.isHelper && failure == .connectionLost ? .helperNotReady : failure))
                    }
                }
            }
            var failures: [Int: Failure] = [:]
            while let (index, result) = try await group.next() {
                switch result {
                case .success(let health):
                    group.cancelAll()
                    lock.withLock { found = addresses[index] }
                    return health
                case .failure(let failure): failures[index] = failure
                }
            }
            // The most telling one. An address of another network just does not answer.
            let telling: [Failure] = [.insecureBlocked, .localNetworkBlocked, .busy, .wrongCertificate, .notOurServer]
            throw telling.first(where: failures.values.contains) ?? failures[0] ?? .unreachable
        }
    }

    /// Before the first connection, and again after one was lost: the server may have another address by now, and the helper another port.
    func prepare(timeout: TimeInterval) async throws {
        let end = uptime() + timeout
        while lock.withLock({ missing == .helperNotReady }), uptime() < end { try await Task.sleep(for: .milliseconds(20)) }
        if lock.withLock({ found == nil && addresses.count > 1 }) { try await find(timeout: timeout) }
    }
    func lost() {
        lock.withLock { found = nil }
        onLost()
    }

    private func health(at address: ServerAddress, timeout: TimeInterval) async throws -> ServerHealth {
        let data = try await send(try request("/health", at: address, timeout: timeout))
        guard let health = try? JSONDecoder().decode(ServerHealth.self, from: data), health.protocol == 1 else { throw isHelper ? Failure.helperNotReady : .notOurServer }
        return health
    }

    /// Whether a recording is on its way to text there, from any device.
    func isBusy() async -> Bool {
        guard let request = try? request("/health", timeout: 2), let data = try? await send(request) else { return false }
        return (try? JSONDecoder().decode(ServerHealth.self, from: data))?.busy ?? false
    }

    public func settings() async throws -> ServerSettings {
        try decode(await send(try request("/v1/settings")))
    }

    public func save(_ settings: ServerSettings) async throws -> ServerSettings {
        var request = try request("/v1/settings", method: "PUT")
        request.httpBody = try JSONEncoder().encode(settings)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try decode(await send(request))
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        guard let value = try? JSONDecoder().decode(T.self, from: data) else { throw Failure.notOurServer }
        return value
    }

    /// For small answers. The timeout of a request starts again with every byte, so a server that sends them slowly would
    /// never let go, and one that sends without end would fill the memory. Here the timeout is for everything.
    private func send(_ request: URLRequest) async throws -> Data {
        do {
            let size = SizeLimit(Self.answerLimit)
            let (data, response) = try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
                group.addTask { [session] in
                    do { return try await session.data(for: request, delegate: size) } catch { throw size.isExceeded ? Failure.notOurServer : error }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(request.timeoutInterval))
                    throw size.hasAnswer ? Failure.timedOut : .unreachable
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw Self.failure(status: status, body: data) }
            return data
        } catch { throw failure(error, request.url) }
    }

    private static let answerLimit: Int64 = 65_536

    static func failure(status: Int, body: Data) -> Failure {
        if status == 401 { return .wrongToken }
        guard let detail = (try? JSONDecoder().decode(ServerErrorBody.self, from: body))?.error else {
            return status == 503 || status == 429 ? .busy : .notOurServer
        }
        if detail.code == "busy" { return .busy }
        return .server(code: detail.code ?? "http_\(status)", message: detail.message ?? "")
    }

    /// Uploads a whole file and reports progress from 0 to 1 while the server works on it.
    /// A short health check first means an unreachable server is noticed in seconds.
    /// `copies` is a folder for a corrected copy, in case the file needs one.
    public func transcribe(file: URL, copies: URL, idleTimeout: TimeInterval = 180,
                           progress: @escaping @Sendable (ServerMessage) -> Void) async throws -> String {
        try await prepare(timeout: 5)
        do { try await find() } catch {
            lost()
            throw error
        }
        var request = try request("/v1/transcriptions", method: "POST", timeout: idleTimeout)
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        let copy = try RecordingFile.correctedCopy(file, in: copies)
        let upload = Upload(samples: RecordingFile.lengthOfOwn(copy ?? file), progress: progress)
        defer { if let copy { try? FileManager.default.removeItem(at: copy) } }
        let task = session.uploadTask(with: request, fromFile: copy ?? file)
        task.delegate = upload
        // The timeout of the request starts again with every byte, also if they say nothing new.
        let watch = Task {
            while true {
                try await Task.sleep(for: .seconds(idleTimeout / 20))
                if upload.giveUp(after: idleTimeout) { return task.cancel() }
            }
        }
        defer { watch.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    upload.whenDone(continuation)
                    task.resume()
                }
            } onCancel: { task.cancel() }
        } catch {
            lost()
            throw failure(error, request.url)
        }
    }

    /// Explains exactly what is wrong with a connection. The raw probe can tell a Local Network block apart.
    public func test() async throws -> ServerHealth {
        let health: ServerHealth
        do { health = try await find() } catch let failure as Failure {
            guard failure.isAway, failure != .wrongCertificate, failure != .notOurServer else { throw failure }
            for address in lock.withLock({ addresses }) {
                do { try await Probe.run(address, timeout: 1) } catch Failure.localNetworkBlocked { throw Failure.localNetworkBlocked } catch {}
            }
            throw failure
        }
        _ = try await settings()
        return health
    }
}

/// Lets a connection to another device through only if its certificate is the one from the code. Who signed it, its
/// name and its dates do not matter. Everything here runs before the first byte of a request is sent.
private final class Guardian: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let fingerprint: String?
    private let lock = NSLock()
    /// Addresses whose last certificate was a wrong one.
    private var wrong: Set<String> = []

    init(fingerprint: String?) { self.fingerprint = fingerprint }

    func rejected(_ host: String, _ port: Int?) -> Bool { lock.withLock { wrong.contains(Self.key(host, port ?? 0)) } }
    /// URLs write IPv6 addresses in brackets.
    private static func key(_ host: String, _ port: Int) -> String { host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) + " \(port)" }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust else { return completionHandler(.cancelAuthenticationChallenge, nil) }
        let trust = space.serverTrust
        let certificate = trust.flatMap { SecTrustCopyCertificateChain($0) as? [SecCertificate] }?.first
        let hash = certificate.map { SHA256.hash(data: SecCertificateCopyData($0) as Data).map { String(format: "%02x", $0) }.joined() }
        let isRight = hash != nil && hash == fingerprint
        lock.withLock { () -> Void in
            let key = Self.key(space.host, space.port)
            if isRight { wrong.remove(key) } else { wrong.insert(key) }
        }
        if isRight, let trust { completionHandler(.useCredential, URLCredential(trust: trust)) } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }

    /// Our server never redirects. Whoever does would get the token or the audio.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Ends a request whose answer gets too long.
private final class SizeLimit: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let limit: Int64
    private let lock = NSLock()
    private var observation: NSKeyValueObservation?
    private var _isExceeded = false, _hasAnswer = false
    var isExceeded: Bool { lock.withLock { _isExceeded } }
    /// Something has arrived.
    var hasAnswer: Bool { lock.withLock { _hasAnswer } }

    init(_ limit: Int64) { self.limit = limit }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.observe(\.countOfBytesReceived) { [weak self] task, _ in
            guard let self, task.countOfBytesReceived > 0 else { return }
            lock.withLock { self._hasAnswer = true }
            guard task.countOfBytesReceived > limit else { return }
            lock.withLock { self._isExceeded = true }
            task.cancel()
        }
    }

    /// As in `Guardian`: a delegate of a task is asked in its place.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Collects the response lines of one upload. URLSession calls it on its own serial queue.
final class Upload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?
    private var outcome: Result<String, Error>?
    private let progress: @Sendable (ServerMessage) -> Void
    /// Length of the audio, if it is known.
    private let samples: Int?
    private var status = 0
    private var buffer = Data()
    private var result: Result<String, Error>?
    /// How far the server is, and since when. No time before it answers.
    private var processed = -1, since: TimeInterval?, isStuck = false
    /// For one line, which can be the text of many hours, or the reason of a refusal.
    static let limit = 16 << 20

    init(samples: Int? = nil, progress: @escaping @Sendable (ServerMessage) -> Void) { (self.samples, self.progress) = (samples, progress) }

    /// A cancelled upload can end before this is called.
    func whenDone(_ continuation: CheckedContinuation<String, Error>) {
        let outcome = lock.withLock {
            if self.outcome == nil { self.continuation = continuation }
            return self.outcome
        }
        if let outcome { continuation.resume(with: outcome) }
    }

    /// Whether the server has not got any further for this long.
    func giveUp(after limit: TimeInterval) -> Bool {
        lock.withLock {
            if let since, uptime() - since > limit { isStuck = true }
            return isStuck
        }
    }

    private func end(_ outcome: Result<String, Error>) {
        let waiting = lock.withLock {
            defer { continuation = nil }
            self.outcome = outcome
            return continuation
        }
        waiting?.resume(with: outcome)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        lock.withLock { since = uptime() }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        defer {
            if buffer.count > Self.limit {
                buffer = Data()
                if result == nil { result = .failure(Failure.notOurServer) }
                dataTask.cancel()
            }
        }
        guard status == 200 else { return }
        while let end = buffer.firstIndex(of: 0x0A) {
            handle(Data(buffer[buffer.startIndex..<end]))
            buffer = Data(buffer[buffer.index(after: end)...])
        }
        // Nothing after the result matters, and the server may keep the connection open.
        if result != nil { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if status == 200, !buffer.isEmpty { handle(buffer) }
        let outcome: Result<String, Error>
        if let result {
            outcome = result
        } else if status != 0, status != 200 {
            // The server may answer 401 or 400 and close before the upload is complete.
            outcome = .failure(ServerClient.failure(status: status, body: buffer))
        } else if lock.withLock({ isStuck }) {
            outcome = .failure(Failure.timedOut)
        } else {
            outcome = .failure(error.map { Failure($0) } ?? Failure.connectionLost)
        }
        end(outcome)
    }

    private func handle(_ line: Data) {
        guard result == nil, let message = ServerMessage(line) else { return }
        switch message {
        // As in live mode: a result for less audio would silently lose words. The recording stays in history.
        case .final(_, let done) where done < samples ?? 0: result = .failure(Failure.incomplete)
        case .final(let text, _): result = .success(text)
        case .error(let code, let text, _): result = .failure(code == "busy" ? Failure.busy : Failure.server(code: code, message: text))
        case .progress(let processed, _):
            lock.withLock { if processed > self.processed { (self.processed, since) = (processed, uptime()) } }
            progress(message)
        default: progress(message)
        }
    }
}

/// Opens a plain TCP connection to learn why a server cannot be reached.
enum Probe {
    static func run(_ address: ServerAddress, timeout: TimeInterval = 6) async throws {
        guard let port = NWEndpoint.Port(rawValue: UInt16(address.port)) else { throw Failure.hostNotFound }
        let connection = NWConnection(host: NWEndpoint.Host(address.host), port: port, using: .tcp)
        let queue = DispatchQueue(label: "tadpole.probe")
        let failure: Failure? = await withCheckedContinuation { continuation in
            let done = Flag()
            // Only runs on `queue`.
            @Sendable func end(_ failure: Failure?) {
                guard !done.isSet else { return }
                done.set()
                connection.cancel()
                continuation.resume(returning: failure)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: end(nil)
                case .waiting(let error), .failed(let error):
                    if connection.currentPath?.unsatisfiedReason == .localNetworkDenied { return end(.localNetworkBlocked) }
                    switch error {
                    case .posix(.ECONNREFUSED), .posix(.ECONNRESET): end(.refused)
                    case .dns: end(.hostNotFound)
                    // Other errors may pass, for example while the first Local Network question is open.
                    default: if case .failed = state { end(.unreachable) }
                    }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                end(connection.currentPath?.unsatisfiedReason == .localNetworkDenied ? .localNetworkBlocked : .unreachable)
            }
        }
        if let failure { throw failure }
    }
}
