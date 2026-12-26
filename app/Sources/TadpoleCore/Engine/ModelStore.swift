import Combine
import Foundation

/// The speech model on this Mac: download, check, delete.
@MainActor
public final class ModelStore: ObservableObject {
    public enum State: Equatable, Sendable {
        case missing
        case downloading(received: Int64, total: Int64)
        /// Stopped by the user or by a quit. `received` bytes are kept.
        case paused(received: Int64, total: Int64)
        case checking
        case ready
        /// `received` bytes are kept, so trying again continues there.
        case failed(message: String, received: Int64)
    }

    @Published public private(set) var state: State
    public let model: SpeechModel
    /// Where the finished model is.
    public let file: URL

    /// Waits after a lost connection. When they are used up without a single new byte, the download fails.
    var backoff: [TimeInterval] = [1, 2, 4, 8, 15, 30]
    var freeSpace: @Sendable (URL) -> Int64? = {
        try? $0.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }
    private let part: URL
    private let canChange: Bool
    private var run: Task<Void, Never>?
    /// Updates of an earlier run do not count any more.
    private var runs = 0

    /// Reads the state from the files. The check of the content was before the finished file got its name, so its
    /// size is enough now.
    public init(folder: URL, model: SpeechModel = .parakeet) {
        self.model = model
        canChange = true
        file = folder.appendingPathComponent(model.fileName)
        part = folder.appendingPathComponent(model.fileName + ".part")
        let received = ModelDownload.size(part)
        Self.deleteOthers(in: folder, than: model, finished: ModelDownload.size(file) == model.size)
        state = ModelDownload.size(file) == model.size ? .ready : received > 0 && received <= model.size ? .paused(received: received, total: model.size) : .missing
    }

    /// Another version may have used another model, and nobody would ever delete it. A part of one is of no use at all. A finished one
    /// stays until this one is `finished`, because the user may still go back to that version.
    private nonisolated static func deleteOthers(in folder: URL, than model: SpeechModel, finished: Bool) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !name.hasPrefix(model.fileName) {
            if name.hasSuffix(".gguf.part") || finished && name.hasSuffix(".gguf") { try? Paths.remove(folder.appendingPathComponent(name)) }
        }
    }

    /// A model of a developer, which is used as it is and never deleted.
    public init(using file: URL) {
        model = .parakeet
        canChange = false
        self.file = file
        part = URL(fileURLWithPath: "/dev/null")
        state = FileManager.default.isReadableFile(atPath: file.path) ? .ready : .missing
    }

    /// For previews and pictures of the UI.
    public init(preview state: State) {
        model = .parakeet
        canChange = false
        file = URL(fileURLWithPath: "/dev/null")
        part = file
        self.state = state
    }

    /// There is a model, or there will be one when the download is done.
    var isAdded: Bool {
        switch state {
        case .missing, .failed(_, 0): return false
        default: return true
        }
    }

    /// Starts or continues the download.
    public func download() {
        guard canChange else { return }
        switch state {
        case .downloading, .checking, .ready: return
        case .missing, .paused, .failed: break
        }
        let before = run
        begin { [model, file, part, backoff, freeSpace] report in
            // It may still be writing.
            await before?.value
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Downloading the speech model")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            try await ModelDownload(model: model, part: part, file: file, backoff: backoff, freeSpace: freeSpace, report: report).run()
            Self.deleteOthers(in: file.deletingLastPathComponent(), than: model, finished: true)
        }
        state = .downloading(received: min(ModelDownload.size(part), model.size), total: model.size)
    }

    private func begin(_ work: @escaping @Sendable (@escaping @Sendable (State) -> Void) async throws -> Void) {
        runs += 1
        let number = runs, part = part
        run = Task.detached(priority: .utility) { [weak self] in
            let show: @Sendable (State) -> Void = { state in
                DispatchQueue.main.async { MainActor.assumeIsolated { if let self, self.runs == number { self.state = state } } }
            }
            do {
                try await work(show)
                show(.ready)
            } catch {
                // After a pause this comes too late to be shown.
                show(.failed(message: Failure(error).message, received: ModelDownload.size(part)))
            }
        }
    }

    public func pause() {
        switch state {
        case .downloading(let received, _): state = .paused(received: received, total: model.size)
        case .checking: state = .paused(received: model.size, total: model.size)
        default: return
        }
        runs += 1
        run?.cancel()
    }

    /// Stops the download and deletes what is there of it.
    public func discard() {
        guard canChange, state != .ready else { return }
        runs += 1
        run?.cancel()
        state = .missing
        let before = run, part = part
        run = Task.detached {
            await before?.value
            try? Paths.remove(part)
        }
    }

    /// Deletes the finished model. Nothing may use it any more.
    func delete() throws {
        guard state == .ready else { return discard() }
        guard canChange else { throw Failure.local("This model was given on the command line, so Tadpole does not delete it.") }
        do { try Paths.remove(file) } catch RecordingFileError.system(_, let code) {
            throw Failure.local("Could not delete the speech model: \(String(cString: strerror(code)))")
        }
        state = .missing
    }

    /// Whether the model is still there. Somebody may have deleted or damaged the file.
    func look() {
        if canChange, state == .ready, ModelDownload.size(file) != model.size { state = .missing }
    }

    /// Ends a download before the app quits. What is there of it stays.
    func stop() async {
        pause()
        await run?.value
    }
}
