import Foundation
import os

/// Where the app keeps its data. Folders are 0700 and files 0600.
public struct Paths: Sendable {
    public let root: URL
    public var recordings: URL { root.appendingPathComponent("recordings", isDirectory: true) }
    public var database: URL { root.appendingPathComponent("history.sqlite") }
    /// Corrected copies of recordings, only while they are read. Not in `recordings`, so none is taken for a recording.
    public var copies: URL { root.appendingPathComponent("copies", isDirectory: true) }
    /// The token of the server on another device. The rest about it is in `server`.
    public var token: URL { root.appendingPathComponent("token") }
    public var server: URL { root.appendingPathComponent("server.json") }
    public var models: URL { root.appendingPathComponent("models", isDirectory: true) }
    /// The certificate, its key and the token for other devices that use this Mac.
    public var sharing: URL { root.appendingPathComponent("sharing", isDirectory: true) }
    /// Kept by the speech helper.
    public var speechSettings: URL { root.appendingPathComponent("speech-settings.json") }
    /// Uploads while the speech helper decodes them.
    public var temp: URL { root.appendingPathComponent("temp", isDirectory: true) }
    /// Texts that history did not take before the app had to end.
    var unsaved: URL { root.appendingPathComponent("unsaved.json") }
    public var lock: URL { root.appendingPathComponent("lock") }

    public init(root: URL) { self.root = root }

    public static var standard: Paths {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return Paths(root: support.appendingPathComponent("Tadpole", isDirectory: true))
    }

    public func recording(_ id: UUID) -> URL {
        recordings.appendingPathComponent(id.uuidString.lowercased() + ".wav")
    }

    public func prepare() throws {
        for folder in [root, recordings, copies, models, sharing, temp] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
        leaveOutOfBackups()
    }

    /// A backup would keep recordings and texts for months. The settings are in the preferences, so they stay in it.
    /// A disk that cannot note this is no reason not to start.
    private func leaveOutOfBackups() {
        var folder = root.resolvingSymlinksInPath(), values = URLResourceValues()
        values.isExcludedFromBackup = true
        do { try folder.setResourceValues(values) } catch {
            Logger(subsystem: "com.alldeploy.tadpole", category: "app").error("the data folder stays in backups: \(error.localizedDescription)")
        }
    }

    /// Drops copies that a crash left behind. Only for the one running app, after it has the lock.
    /// Nothing else is touched, and a link to another folder is not followed.
    public func emptyCopies() {
        var info = stat()
        guard lstat(copies.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: copies.path)) ?? []
            where name.hasSuffix(".wav") && UUID(uuidString: String(name.dropLast(4))) != nil {
            try? Self.remove(copies.appendingPathComponent(name))
        }
    }

    /// Waits until a file is really on the disk. Otherwise a power cut can leave a file with its name and size, but without
    /// its content. Not every disk knows the thorough way.
    public static func flush(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    /// Deletes a file, also one that is locked in Finder. A missing file is fine.
    static func remove(_ url: URL) throws {
        if unlink(url.path) == 0 || errno == ENOENT { return }
        let code = errno
        var info = stat()
        if code == EPERM, lstat(url.path, &info) == 0, lchflags(url.path, info.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND)) == 0,
           unlink(url.path) == 0 { return }
        throw RecordingFileError.system("Could not delete a file", code)
    }
}

/// Held while the app runs, so a second copy never treats a live recording as a leftover.
public final class InstanceLock {
    private let fd: Int32

    /// nil if another copy has it. Anything else that goes wrong is an error, or the app would just be gone without a word.
    public init?(url: URL) throws {
        // It may have become read-only.
        chmod(url.path, 0o600)
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw RecordingFileError.system("Could not open \(url.path)", errno) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK { return nil }
            throw RecordingFileError.system("Could not lock \(url.path)", code)
        }
        self.fd = fd
    }

    deinit { close(fd) }
}
