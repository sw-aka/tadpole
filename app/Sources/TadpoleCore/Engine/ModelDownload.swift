import CryptoKit
import Foundation

/// One run of the download, away from the main thread: get the missing bytes, check everything, give the file its name.
///
/// The address names one exact version of the file, so a part from an earlier day can be continued without asking
/// whether the file has changed. The size in every answer and the SHA-256 at the end prove it.
struct ModelDownload: Sendable {
    let model: SpeechModel
    let part: URL
    let file: URL
    let backoff: [TimeInterval]
    let freeSpace: @Sendable (URL) -> Int64?
    let report: @Sendable (ModelStore.State) -> Void

    static func size(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    func run() async throws {
        try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if Self.size(part) > model.size { try Paths.remove(part) }
        try checkSpace()
        var failures = 0
        while Self.size(part) < model.size {
            let before = Self.size(part)
            do { try await fetch(from: before) } catch let error as Problem where error.mayPass {
                if Self.size(part) > before { failures = 0 }
                guard failures < backoff.count else { throw Failure.local(error.message) }
                try await Task.sleep(for: .seconds(backoff[failures]))
                failures += 1
            } catch let error as Problem { throw Failure.local(error.message) }
        }
        report(.checking)
        guard try hash() == model.sha256 else {
            try Paths.remove(part)
            throw Failure.local("The downloaded file is damaged, so it was deleted. Try again.")
        }
        try Task.checkCancellation()
        // From then on only its size is looked at.
        do { try Paths.flush(part) } catch { throw Failure.local("Could not save the speech model: \(error.localizedDescription)") }
        chmod(part.path, 0o600)
        guard rename(part.path, file.path) == 0 else {
            throw Failure.local("Could not save the speech model: \(String(cString: strerror(errno)))")
        }
    }

    struct Problem: Error {
        let message: String
        let mayPass: Bool
        static let full = Problem(message: "The disk is full. Make some space, then try again.", mayPass: false)
        static let foreign = Problem(message: "The download server sent another file than expected. Try again later.", mayPass: false)
    }

    private func checkSpace() throws {
        // Some room has to be left for the rest of the Mac.
        let needed = model.size - Self.size(part) + 200_000_000
        guard let free = freeSpace(part.deletingLastPathComponent()), free < needed else { return }
        func text(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        throw Failure.local("Not enough free space. The download needs \(text(needed)), and \(text(free)) are free.")
    }

    private func fetch(from offset: Int64) async throws {
        var request = URLRequest(url: model.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        // A compressed answer would have other offsets.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let writer = try PartWriter(part, offset: offset, model: model) { [report, model] in report(.downloading(received: $0, total: model.size)) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: writer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                writer.done = { continuation.resume(with: $0) }
                task.resume()
            }
        } onCancel: { task.cancel() }
        try Task.checkCancellation()
    }

    private func hash() throws -> String {
        let handle = try FileHandle(forReadingFrom: part)
        defer { try? handle.close() }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 4 << 20), !data.isEmpty else { return false }
            hash.update(data: data)
            return true
        }) { try Task.checkCancellation() }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Writes one answer to the file. URLSession calls it on its own serial queue.
private final class PartWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    var done: ((Result<Void, Error>) -> Void)?
    private let fd: Int32
    private var size: Int64
    private let isContinued: Bool
    private let model: SpeechModel
    private let progress: @Sendable (Int64) -> Void
    private var problem: ModelDownload.Problem?
    private var shown: TimeInterval = 0

    init(_ url: URL, offset: Int64, model: SpeechModel, progress: @escaping @Sendable (Int64) -> Void) throws {
        fd = open(url.path, O_CREAT | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ModelDownload.Problem(message: "Could not save the download: \(String(cString: strerror(errno)))", mayPass: false) }
        size = offset
        isContinued = offset > 0
        self.model = model
        self.progress = progress
    }

    deinit { close(fd) }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let response = response as? HTTPURLResponse
        switch response?.statusCode ?? 0 {
        case 206 where response?.value(forHTTPHeaderField: "Content-Range")?.trimmingCharacters(in: .whitespaces) == "bytes \(size)-\(model.size - 1)/\(model.size)": break
        case 200:
            // The whole file, also if only the rest was asked for. A page of something in between often has no length, and must not
            // replace what is already there.
            if response?.expectedContentLength == model.size { restart() } else { problem = .foreign }
        case 206, 416:
            // What is there does not fit to the file. Without it, the next try gets everything.
            if isContinued { restart() }
            problem = isContinued ? .init(message: ModelDownload.Problem.foreign.message, mayPass: true) : .foreign
        case 404, 410:
            problem = .init(message: "The speech model is no longer at its address. Update Tadpole and try again.", mayPass: false)
        case let status where status == 408 || status == 429 || status >= 500:
            problem = .init(message: "The download server has a problem (error \(status)). Try again later.", mayPass: true)
        case let status:
            problem = .init(message: "The download server refused the download (error \(status)). Try again later.", mayPass: false)
        }
        completionHandler(problem == nil ? .allow : .cancel)
    }

    private func restart() {
        size = 0
        if ftruncate(fd, 0) != 0 { problem = .full }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard problem == nil else { return }
        guard size + Int64(data.count) <= model.size else {
            problem = .foreign
            return dataTask.cancel()
        }
        for region in data.regions {
            var done = 0
            while done < region.count {
                let count = region.withUnsafeBytes { pwrite(fd, $0.baseAddress! + done, $0.count - done, off_t(size)) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    problem = errno == ENOSPC || errno == EDQUOT ? .full : .init(message: "Could not save the download: \(String(cString: strerror(errno)))", mayPass: false)
                    return dataTask.cancel()
                }
                done += count
                size += Int64(count)
            }
        }
        // More often would only keep the main thread busy.
        guard uptime() - shown > 0.2 else { return }
        shown = uptime()
        progress(size)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        fsync(fd)
        let result: Result<Void, Error>
        if let problem {
            result = .failure(problem)
        } else if let error {
            let isOffline = [NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorDataNotAllowed].contains((error as NSError).code)
            result = .failure((error as? URLError)?.code == .cancelled ? CancellationError() : ModelDownload.Problem(
                message: isOffline ? "There is no internet connection. Try again when it is back." : "The connection was lost. Try again to go on where it stopped.", mayPass: true))
        } else {
            // Ended early without an error: the loop asks for the rest.
            result = size == model.size ? .success(()) : .failure(ModelDownload.Problem(message: "The connection was lost. Try again to go on where it stopped.", mayPass: true))
        }
        done?(result)
        done = nil
    }
}
