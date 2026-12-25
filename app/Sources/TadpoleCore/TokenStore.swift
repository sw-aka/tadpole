import Foundation

/// The access token in a file that only the user can read, like the one of the server.
public struct FileTokenStore: Sendable {
    private let url: URL
    public init(_ url: URL) { self.url = url }

    /// Empty if no token is saved.
    public func read() throws -> String {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return "" }
        guard fd >= 0 else { throw Self.error("read", errno) }
        defer { close(fd) }
        do {
            let data = try FileHandle(fileDescriptor: fd).readToEnd() ?? Data()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch { throw Self.error("read", errno) }
    }

    /// Writes a new file and puts it in place of the old one, so there is never half a token or one that others can read.
    public func save(_ token: String) throws {
        guard !token.isEmpty else {
            guard unlink(url.path) == 0 || errno == ENOENT else { throw Self.error("delete", errno) }
            return
        }
        let new = url.path + ".new"
        // Left over from a crash.
        unlink(new)
        let fd = open(new, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.error("save", errno) }
        let data = Data(token.utf8)
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        // A disk that is full may write only a part, without an error.
        var code = written == data.count ? 0 : written < 0 ? errno : ENOSPC
        if code == 0, fsync(fd) != 0 { code = errno }
        close(fd)
        if code == 0, rename(new, url.path) != 0 { code = errno }
        guard code == 0 else {
            unlink(new)
            throw Self.error("save", code)
        }
    }

    private static func error(_ action: String, _ code: Int32) -> Failure {
        .local("Could not \(action) the access token: \(String(cString: strerror(code)))")
    }
}
