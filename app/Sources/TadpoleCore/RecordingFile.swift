import Foundation

public let sampleRate = 16_000

/// Audio that is still growing. The live session reads from it by sample offset.
public protocol AudioSource: AnyObject, Sendable {
    /// Samples that can be read now.
    var available: Int { get }
    /// Total length, known once the recording has ended.
    var total: Int? { get }
    /// PCM16 little endian for samples `offset ..< offset + count`.
    func read(offset: Int, count: Int) throws -> Data
}

public enum RecordingFileError: Error, LocalizedError {
    case system(String, Int32)
    case notWAV

    /// Short reason for the box, such as "disk full".
    var reason: String {
        switch self {
        case .system(_, ENOSPC), .system(_, EDQUOT): return "disk full"
        case .system(_, let code): return String(cString: strerror(code)).lowercased()
        case .notWAV: return "unreadable file"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .system(let action, let code): return "\(action): \(String(cString: strerror(code)))"
        case .notWAV: return "The audio file is not a readable WAV file."
        }
    }
}

/// A WAV file (PCM16, 16 kHz, mono) that can be read while it is written. Samples go straight to the
/// system with `write`, so a crash loses at most the last few milliseconds, and nothing is kept in memory.
public final class RecordingFile: AudioSource, @unchecked Sendable {
    public static let headerSize = 44

    public let url: URL
    private let fd: Int32
    private let lock = NSLock()
    private var written = 0
    private var finished = false
    /// Tests use this to act out a full disk.
    private let capacity: Int
    /// And this one a slow disk.
    private let flush: @Sendable (Int32) -> Void

    public init(creating url: URL, capacity: Int = .max, flush: @escaping @Sendable (Int32) -> Void = { fsync($0) }) throws {
        self.url = url
        self.capacity = capacity
        self.flush = flush
        fd = open(url.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw RecordingFileError.system("Could not create the recording", errno) }
        do {
            try Self.writeAll(fd, Self.header(samples: 0), at: 0)
        } catch {
            close(fd)
            unlink(url.path)
            throw error
        }
    }

    deinit { close(fd) }

    public var available: Int { lock.withLock { written } }
    public var total: Int? { lock.withLock { finished ? written : nil } }

    public func append(_ samples: [Int16]) throws {
        guard !samples.isEmpty else { return }
        let offset = lock.withLock { written }
        guard offset + samples.count <= capacity else { throw RecordingFileError.system("Could not write the recording", ENOSPC) }
        let data = samples.map(\.littleEndian).withUnsafeBytes { Data($0) }
        try Self.writeAll(fd, data, at: Self.headerSize + offset * 2)
        lock.withLock { written = offset + samples.count }
    }

    /// Writes the final length into the header. No samples may be added afterwards.
    /// The length counts as final even if the header write fails; `repair` can fix the header later.
    /// `whenComplete` is called when everybody can read the whole file, before the wait for the disk.
    public func finish(whenComplete: () -> Void = {}) throws {
        let count = lock.withLock { finished = true; return written }
        try Self.writeAll(fd, Self.header(samples: count), at: 0)
        whenComplete()
        flush(fd)
    }

    public func read(offset: Int, count: Int) throws -> Data {
        var data = Data(count: count * 2)
        var done = 0
        while done < data.count {
            let n = data.withUnsafeMutableBytes { buffer in
                pread(fd, buffer.baseAddress! + done, buffer.count - done, off_t(Self.headerSize + offset * 2 + done))
            }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw RecordingFileError.system("Could not read the recording", n == 0 ? EIO : errno) }
            done += n
        }
        return data
    }

    /// Fixes the header of a recording whose app was killed. Returns its length in samples.
    @discardableResult
    public static func repair(_ url: URL) throws -> Int {
        let fd = open(url.path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw RecordingFileError.system("Could not open the recording", errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw RecordingFileError.system("Could not read the recording", errno) }
        let samples = max(0, (Int(info.st_size) - headerSize) / 2)
        try writeAll(fd, header(samples: samples), at: 0)
        ftruncate(fd, off_t(headerSize + samples * 2))
        fchmod(fd, 0o600)
        return samples
    }

    /// Like `repair`, but the time of the last write stays: it is the end of the recording.
    static func repairKeepingDate(_ url: URL) throws -> (samples: Int, ended: Date?) {
        let files = FileManager.default
        let ended = try? files.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        defer { if let ended { try? files.setAttributes([.modificationDate: ended], ofItemAtPath: url.path) } }
        return (try repair(url), ended)
    }

    /// Length by file size, whatever the header says. nil if the file cannot be read.
    static func length(_ url: URL) -> Int? {
        guard access(url.path, R_OK) == 0,
              let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int else { return nil }
        return max(0, (size - headerSize) / 2)
    }

    /// The same, but only for a file of ours that is complete. Others can have another rate or format.
    static func lengthOfOwn(_ url: URL) -> Int? {
        guard let samples = length(url), let reader = try? FileHandle(forReadingFrom: url),
              (try? reader.read(upToCount: headerSize)) == header(samples: samples) else { return nil }
        return samples
    }

    /// For reading a recording whose header still says it is empty. Repairs it, or if that fails, returns a
    /// repaired copy in `folder` that the caller deletes. nil means the file itself is fine. The copy shares its storage
    /// with the original, so it is quick and small. Files without that header are never changed.
    public static func correctedCopy(_ url: URL, in folder: URL) throws -> URL? {
        let reader = try FileHandle(forReadingFrom: url)
        guard try reader.read(upToCount: headerSize) == header(samples: 0), let samples = length(url), samples > 0,
              (try? repairKeepingDate(url)) == nil else { return nil }
        let files = FileManager.default
        let copy = folder.appendingPathComponent("\(UUID().uuidString).wav")
        do {
            try files.copyItem(at: url, to: copy)
            // The copy also has what may have prevented the repair.
            try? files.setAttributes([.immutable: false], ofItemAtPath: copy.path)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            try repair(copy)
        } catch {
            try? Paths.remove(copy)
            throw error
        }
        return copy
    }

    static func header(samples: Int) -> Data {
        // A WAV length field has 32 bits. Longer files keep the largest even value.
        let bytes = UInt32(min(samples * 2, Int(UInt32.max) - 37))
        var data = Data()
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8); add(bytes + 36)
        data.append(contentsOf: "WAVEfmt ".utf8); add(UInt32(16))
        add(UInt16(1)); add(UInt16(1))
        add(UInt32(sampleRate)); add(UInt32(sampleRate * 2)); add(UInt16(2)); add(UInt16(16))
        data.append(contentsOf: "data".utf8); add(bytes)
        return data
    }

    private static func writeAll(_ fd: Int32, _ data: Data, at offset: Int) throws {
        var done = 0
        while done < data.count {
            let n = data.withUnsafeBytes { pwrite(fd, $0.baseAddress! + done, $0.count - done, off_t(offset + done)) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw RecordingFileError.system("Could not write the recording", errno) }
            done += n
        }
    }
}
