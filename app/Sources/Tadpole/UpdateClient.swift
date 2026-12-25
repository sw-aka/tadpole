import CryptoKit
import Foundation

/// Finds and downloads releases. Nothing here decides when.
struct UpdateClient: Sendable {
    static let archiveLimit: Int64 = 300_000_000

    let repository: ReleaseRepository
    /// Every address, also after a redirect, has to pass this.
    var isAllowed: @Sendable (URL) -> Bool = Self.isGitHub
    var limit = Self.archiveLimit
    var session = Self.session

    /// Keeps no cookies or cache, and does not name the installed version.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = ["User-Agent": "Tadpole"]
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 3600
        return URLSession(configuration: configuration)
    }()

    @Sendable static func isGitHub(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        return host == "github.com" || host == "api.github.com" || host.hasSuffix(".githubusercontent.com")
    }

    func latest() async throws -> ReleaseVersion {
        var request = URLRequest(url: repository.latest)
        request.httpMethod = "HEAD"
        // The redirect is the answer, so it is not followed.
        guard isAllowed(repository.latest),
              let response = try await session.data(for: request, delegate: Watcher(isAllowed: { _ in false })).1 as? HTTPURLResponse,
              (301...308).contains(response.statusCode), let location = response.value(forHTTPHeaderField: "Location"),
              let address = URL(string: location, relativeTo: repository.latest)?.absoluteURL,
              let version = repository.version(at: address) else {
            throw UpdateProblem("Tadpole could not find out the newest version. Try again later.")
        }
        return version
    }

    /// Plain text, or nothing: the update works without its notes.
    func notes(_ version: ReleaseVersion) async -> String {
        struct Reply: Decodable { let body: String? }
        guard let file = try? await fetch(repository.notes(version), limit: 1_000_000) else { return "" }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let data = try? Data(contentsOf: file), let body = try? JSONDecoder().decode(Reply.self, from: data).body else { return "" }
        let text = body.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars
            .filter { $0 == "\n" || $0 == "\t" || !($0.properties.generalCategory == .control || $0.properties.generalCategory == .format) }
        return String(String(String.UnicodeScalarView(text)).trimmingCharacters(in: .whitespacesAndNewlines).prefix(20_000))
    }

    /// Puts the archive at `file`. The checksum only finds damage; the signature decides whether the app is trusted.
    func download(_ version: ReleaseVersion, to file: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let list = try await fetch(repository.checksum(version), limit: 1000)
        defer { try? FileManager.default.removeItem(at: list) }
        let words = try String(contentsOf: list, encoding: .utf8).split(whereSeparator: \.isWhitespace)
        guard let checksum = words.first?.lowercased(), checksum.wholeMatch(of: #/[0-9a-f]{64}/#) != nil,
              words.count == 1 || words.count == 2 && words[1].hasSuffix("Tadpole-\(version).zip") else {
            throw UpdateProblem("The checksum of the update could not be read. Try again later.")
        }
        let archive = try await fetch(repository.archive(version), limit: limit, progress: progress)
        do { try FileManager.default.moveItem(at: archive, to: file) } catch {
            try? FileManager.default.removeItem(at: archive)
            throw error
        }
        let found = SHA256.hash(data: try Data(contentsOf: file, options: .alwaysMapped)).map { String(format: "%02x", $0) }.joined()
        guard found == checksum else { throw UpdateProblem("The downloaded update is damaged. Try again.") }
    }

    /// Returns a temporary file.
    private func fetch(_ url: URL, limit: Int64, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let watcher = Watcher(isAllowed: isAllowed, limit: limit, progress: progress)
        do {
            guard isAllowed(url) else { throw UpdateProblem("") }
            let (file, response) = try await session.download(from: url, delegate: watcher)
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max
            guard (response as? HTTPURLResponse)?.statusCode == 200, size <= limit else {
                try? FileManager.default.removeItem(at: file)
                throw UpdateProblem("")
            }
            return file
        } catch {
            if watcher.isTooLarge { throw UpdateProblem("The update is larger than expected, so it was not downloaded.") }
            if error is UpdateProblem { throw UpdateProblem("GitHub did not return the update. Try again later.") }
            throw error
        }
    }
}

/// Follows one request: where it is redirected, how far it is, and that it does not get too large.
private final class Watcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let isAllowed: @Sendable (URL) -> Bool
    private let limit: Int64
    private let progress: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?
    private let lock = NSLock()
    private var _isTooLarge = false
    var isTooLarge: Bool { lock.withLock { _isTooLarge } }

    init(isAllowed: @escaping @Sendable (URL) -> Bool, limit: Int64 = .max, progress: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.isAllowed = isAllowed; self.limit = limit; self.progress = progress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.observe(\.countOfBytesReceived) { [weak self] task, _ in
            guard let self else { return }
            let expected = task.countOfBytesExpectedToReceive
            if max(task.countOfBytesReceived, expected) > limit {
                lock.withLock { self._isTooLarge = true }
                task.cancel()
            } else if expected > 0 {
                progress(min(1, Double(task.countOfBytesReceived) / Double(expected)))
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(isAllowed) == true ? request : nil)
    }
}
