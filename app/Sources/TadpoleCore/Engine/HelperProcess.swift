import Foundation
import os

private let log = Logger(subsystem: "com.alldeploy.tadpole", category: "helper")

/// A child process that speaks JSON lines. All its work is on a queue of its own, so neither a full pipe nor a hung
/// child can hold up the app. The callbacks come on the main thread, in order.
final class HelperProcess: @unchecked Sendable {
    private let queue = DispatchQueue(label: "tadpole.helper", qos: .userInitiated)
    private let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private var readers: [LineReader] = []
    private var isInputOpen = true
    private var hasEnded = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private let onLine: @MainActor (Data) -> Void
    private let onExit: @MainActor () -> Void

    /// `onExit` is called once, also if the program could not be started.
    init(_ program: URL, _ arguments: [String], folder: URL, onLine: @escaping @MainActor (Data) -> Void, onExit: @escaping @MainActor () -> Void) {
        self.onLine = onLine
        self.onExit = onExit
        process.executableURL = program
        process.arguments = arguments
        process.currentDirectoryURL = folder
        // Not our whole environment. It could have settings for the helper in it.
        let own = ProcessInfo.processInfo.environment
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"].merging(own.filter { ["HOME", "TMPDIR", "USER", "LANG"].contains($0.key) }) { a, _ in a }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // `Process` closes them in its own children. This is for programs that are started in any other way.
        for pipe in [input, output, errors] {
            for handle in [pipe.fileHandleForReading, pipe.fileHandleForWriting] { _ = fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC) }
        }
        let fd = input.fileHandleForWriting.fileDescriptor
        // Writing to a helper that is gone must be an error, and not the end of the app.
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
    }

    func start() {
        queue.async { [self] in
            process.terminationHandler = { [self] _ in queue.async { self.ended() } }
            do { try process.run() } catch {
                log.error("the speech helper could not be started: \(error.localizedDescription, privacy: .public)")
                return ended()
            }
            let home = NSHomeDirectory()
            readers = [
                LineReader(output.fileHandleForReading, queue) { [self] line in main { self.onLine(line) } },
                LineReader(errors.fileHandleForReading, queue) { line in
                    let text = String(decoding: line.prefix(1000), as: UTF8.self).replacingOccurrences(of: home, with: "~")
                    log.info("\(text, privacy: .public)")
                },
            ]
        }
    }

    func send(_ line: Data) {
        queue.async { [self] in
            guard isInputOpen, !hasEnded else { return }
            let data = line + [0x0A]
            let count = data.withUnsafeBytes { write(input.fileHandleForWriting.fileDescriptor, $0.baseAddress, $0.count) }
            // Our few short lines always fit into the pipe, unless the helper does not read them any more.
            if count != data.count { kill(SIGKILL) }
        }
    }

    /// Closing its input tells the helper to end. If it does not, it is made to.
    func stop(patience: TimeInterval = 3) async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard !hasEnded else { return continuation.resume() }
                waiting.append(continuation)
                closeInput()
                queue.asyncAfter(deadline: .now() + patience) { self.kill(SIGTERM) }
                queue.asyncAfter(deadline: .now() + patience + 1) { self.kill(SIGKILL) }
            }
        }
    }

    func kill() { queue.async { self.kill(SIGKILL) } }

    private func kill(_ signal: Int32) {
        if !hasEnded, process.isRunning { Darwin.kill(process.processIdentifier, signal) }
    }

    private func closeInput() {
        guard isInputOpen else { return }
        isInputOpen = false
        try? input.fileHandleForWriting.close()
    }

    private func ended() {
        guard !hasEnded else { return }
        // Its last words may still be in the pipe.
        readers.forEach { $0.finish() }
        readers = []
        hasEnded = true
        closeInput()
        process.terminationHandler = nil
        main { self.onExit() }
        waiting.forEach { $0.resume() }
        waiting = []
    }

    private func main(_ action: @escaping @MainActor () -> Void) { DispatchQueue.main.async { MainActor.assumeIsolated { action() } } }
}

/// Splits what comes out of a pipe into lines. Only used on one queue.
private final class LineReader: @unchecked Sendable {
    private static let longest = 1 << 20
    private let handle: FileHandle
    private let source: DispatchSourceRead
    private let onLine: (Data) -> Void
    private var buffer = Data()
    private var isOpen = true

    init(_ handle: FileHandle, _ queue: DispatchQueue, onLine: @escaping (Data) -> Void) {
        self.handle = handle
        self.onLine = onLine
        let fd = handle.fileDescriptor
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        // The source must be gone before its file is closed.
        source.setCancelHandler { try? handle.close() }
        source.resume()
    }

    private func read() {
        var bytes = [UInt8](repeating: 0, count: 1 << 16)
        while isOpen {
            let count = Darwin.read(handle.fileDescriptor, &bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN { return }
            guard count > 0 else { return close() }
            buffer.append(contentsOf: bytes[..<count])
            while let end = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<end])
                buffer = Data(buffer[buffer.index(after: end)...])
                if !line.isEmpty { onLine(line) }
            }
            if buffer.count > Self.longest { buffer = Data() }
        }
    }

    func finish() { read(); close() }

    private func close() {
        guard isOpen else { return }
        isOpen = false
        source.cancel()
    }
}
