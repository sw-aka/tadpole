import CryptoKit
import Foundation
import Security
import TadpoleCore

/// Checks a downloaded release and puts it in the place of an app.
struct UpdateInstaller: Sendable {
    static let identifier = "com.alldeploy.tadpole"
    static let helper = "Helpers/tadpole-server"

    /// The app to replace: the running one.
    let app: URL
    let running: ReleaseVersion
    /// The leaf certificate that signed it.
    let certificate: Data
    /// Unpacked. Keeps a damaged archive from filling the disk.
    var sizeLimit = 1_000_000_000
    /// How long a new program may take to end when it is tried out. macOS looks at new programs before it runs them.
    var trialTime: TimeInterval = 30
    var freeSpace: @Sendable (URL) -> Int? = { try? $0.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity }

    /// A folder on the volume of the app that only this user can open, in a place where nobody else can rename it.
    /// So nobody can change the new app between the check and the swap.
    func makeFolder() throws -> URL {
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        guard chmod(folder.path, 0o700) == 0, let mine = Self.status(folder), let place = Self.status(app.deletingLastPathComponent()),
              mine.st_uid == getuid(), mine.st_dev == place.st_dev else {
            try? FileManager.default.removeItem(at: folder)
            throw UpdateProblem("Tadpole could not make a private folder for the update.")
        }
        return folder
    }

    /// Why this copy cannot be replaced, or nil.
    var obstacle: String? {
        if app.path.contains("/AppTranslocation/") { return "Move Tadpole to the Applications folder and open it from there. Then it can update itself." }
        let folder = app.deletingLastPathComponent().path
        guard let status = Self.status(app), status.st_mode & S_IFMT == S_IFDIR, status.st_uid == getuid(), access(folder, W_OK) == 0, access(app.path, W_OK) == 0 else {
            return "Tadpole is not allowed to replace itself in \(folder). Download the new version from the release page and install it yourself."
        }
        return nil
    }

    /// Unpacks the archive into the private folder and returns the app when everything about it is right.
    func prepare(_ archive: URL, version: ReleaseVersion, in folder: URL) throws -> URL {
        let damaged = UpdateProblem("The downloaded update is damaged. Try again.")
        let total = try Self.run("/usr/bin/zipinfo", ["-t", archive.path])
        guard total.status == 0, let match = total.output.firstMatch(of: #/, ([0-9]+) bytes uncompressed/#), let size = Int(match.1) else { throw damaged }
        let large = UpdateProblem("The update is larger than expected, so it was not installed.")
        guard size <= sizeLimit else { throw large }
        let unpacked = folder.appendingPathComponent("unpacked", isDirectory: true)
        try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // The sizes in the archive can be wrong, so what is written counts too.
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", "--noacl", archive.path, unpacked.path]
        ditto.standardOutput = FileHandle.nullDevice
        ditto.standardError = FileHandle.nullDevice
        try ditto.run()
        while ditto.isRunning {
            if Task.isCancelled || Self.size(of: unpacked) > sizeLimit { ditto.terminate() }
            usleep(20_000)
        }
        try Task.checkCancellation()
        guard Self.size(of: unpacked) <= sizeLimit else { throw large }
        guard ditto.terminationReason == .exit, ditto.terminationStatus == 0 else {
            if let free = freeSpace(folder), free < size { throw UpdateProblem("There is not enough free space for the update. Make some space, then try again.") }
            throw damaged
        }
        guard try FileManager.default.contentsOfDirectory(atPath: unpacked.path) == ["Tadpole.app"] else {
            throw UpdateProblem("The update has files that do not belong to Tadpole. It was not installed.")
        }
        let new = unpacked.appendingPathComponent("Tadpole.app", isDirectory: true)
        try Self.eachFile(in: new) { path, status in
            let kind = status.st_mode & S_IFMT
            guard kind == S_IFDIR || kind == S_IFREG && status.st_nlink == 1 else {
                throw UpdateProblem("The update has links in it. It was not installed.")
            }
            // The signature does not cover these: other users must not be able to change the app later.
            guard lchmod(path, status.st_mode & 0o755) == 0 else { throw damaged }
        }
        try check(new, version: version)
        try Self.eachFile(in: new) { path, status in
            guard removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW) == 0 || errno == ENOATTR else { throw damaged }
            guard status.st_mode & S_IFMT == S_IFREG else { return }
            // The old app is deleted soon after the swap. A power cut must not leave a new one without its content.
            do { try Paths.flush(URL(fileURLWithPath: path)) } catch {
                throw UpdateProblem("The update could not be saved: \(error.localizedDescription)")
            }
        }
        try tryOut(new, home: folder)
        return new
    }

    /// Starts both programs, because the old app is deleted before anybody knows whether the new one runs on this Mac. They do not know the
    /// option, so they end before they open or change anything. How they end does not matter, only that they do it by themselves.
    func tryOut(_ new: URL, home: URL) throws {
        let contents = new.appendingPathComponent("Contents")
        let name = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist"))?["CFBundleExecutable"] as? String ?? "Tadpole"
        for program in ["MacOS/" + name, Self.helper] {
            // Twice, in case macOS was only slow or busy the first time.
            guard try Self.starts(contents.appendingPathComponent(program), home, trialTime) || Self.starts(contents.appendingPathComponent(program), home, trialTime) else {
                throw UpdateProblem("The new version does not start on this Mac, so it was not installed. You can go on with this one, try again, or install the new version yourself from the release page.")
            }
        }
    }

    private static func starts(_ program: URL, _ home: URL, _ limit: TimeInterval) throws -> Bool {
        let process = Process()
        process.executableURL = program
        process.arguments = ["--no-such-option"]
        // Whatever it does, it does not find the data of the user.
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home.path, "CFFIXED_USER_HOME": home.path]
        process.currentDirectoryURL = home
        for keyPath in [\Process.standardInput, \.standardOutput, \.standardError] { process[keyPath: keyPath] = FileHandle.nullDevice }
        do { try process.run() } catch { return false }
        let end = uptime() + limit
        while process.isRunning {
            if Task.isCancelled || uptime() > end { kill(process.processIdentifier, SIGKILL) }
            usleep(20_000)
        }
        try Task.checkCancellation()
        return process.terminationReason == .exit
    }

    /// Signature, version and what this Mac needs for it.
    func check(_ new: URL, version: ReleaseVersion) throws {
        let foreign = UpdateProblem("The downloaded app is not signed by the makers of Tadpole. It was not installed.")
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let hash = Insecure.SHA1.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
        let text = "identifier \"\(Self.identifier)\" and certificate leaf = H\"\(hash)\""
        guard SecStaticCodeCreateWithPath(new as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else { throw foreign }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess, Self.leafCertificate(code) == certificate,
              let info = Self.information(code)[kSecCodeInfoPList as String] as? [String: Any],
              info["CFBundleIdentifier"] as? String == Self.identifier else { throw foreign }
        // The signature of a program with several parts is only compared with ours for the part this Mac runs.
        try Self.eachFile(in: new) { path, status in
            guard status.st_mode & S_IFMT != S_IFREG || Self.isSafeKind(path) else { throw foreign }
        }
        try checkHelpers(of: new, foreign)
        guard let found = (info["CFBundleShortVersionString"] as? String).flatMap(ReleaseVersion.init), found == version, found > running else {
            throw UpdateProblem("The downloaded app is not version \(version). It was not installed.")
        }
        if let minimum = info["LSMinimumSystemVersion"] as? String {
            let parts = minimum.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
            guard ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: parts[0], minorVersion: parts[1], patchVersion: parts[2])) else {
                throw UpdateProblem("Tadpole \(version) needs macOS \(minimum) or later.")
            }
        }
    }

    /// macOS accepts any helper with our signature, also one from an older release. The app names the exact one.
    private func checkHelpers(of new: URL, _ foreign: UpdateProblem) throws {
        let contents = new.appendingPathComponent("Contents")
        let seal = NSDictionary(contentsOf: contents.appendingPathComponent("_CodeSignature/CodeResources"))
        let expected = (seal?["files2"] as? [String: Any] ?? [:]).compactMapValues { ($0 as? [String: Any])?["cdhash"] as? Data }
        guard expected[Self.helper] != nil else { throw foreign }
        for (name, hash) in expected {
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(contents.appendingPathComponent(name) as CFURL, [], &code) == errSecSuccess, let code,
                  Self.information(code)[kSecCodeInfoUnique as String] as? Data == hash else { throw foreign }
        }
    }

    /// False for a program with several parts, or one for another processor.
    private static func isSafeKind(_ path: String) -> Bool {
        guard let file = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? file.close() }
        guard let start = try? file.read(upToCount: 12) else { return true }
        let words = stride(from: 0, to: start.count / 4 * 4, by: 4).map { at in (0..<4).reduce(UInt32(0)) { $0 | UInt32(start[at + $1]) << (8 * UInt32($1)) } }
        switch words.first {
        case 0xBEBA_FECA, 0xBFBA_FECA, 0xCAFE_BABE, 0xCAFE_BABF, 0xFEED_FACE, 0xCEFA_EDFE, 0xCFFA_EDFE: return false
        case 0xFEED_FACF: return words.count == 3 && words[1] == UInt32(CPU_TYPE_ARM64) && words[2] & 0x00FF_FFFF == 0
        default: return true
        }
    }

    /// Exchanges the two apps in one step, so there is a complete app in place at every moment. The old one is then
    /// where the new one was. If `finish` fails, they change places again.
    func swap(_ new: URL, finish: () throws -> Void) throws {
        // Someone may have installed another version by hand since this one was started.
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleShortVersionString"] as? String == running.description else {
            throw UpdateProblem("Tadpole was replaced while it was running. Quit it and open it again.")
        }
        guard renamex_np(new.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            if errno == EPERM || errno == EACCES {
                throw UpdateProblem("macOS did not let Tadpole replace itself. Download the new version from the release page and install it yourself.")
            }
            throw UpdateProblem("The update could not be put in place: \(String(cString: strerror(errno))).")
        }
        do { try finish() } catch {
            guard renamex_np(new.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
                throw UpdateProblem("The update is installed, but Tadpole could not open it again. Quit Tadpole and open it yourself.")
            }
            throw error
        }
    }

    /// The certificate that signed an app, or nil if it is unsigned or signed ad hoc.
    static func leafCertificate(of app: URL) -> Data? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        return leafCertificate(code)
    }

    private static func leafCertificate(_ code: SecStaticCode) -> Data? {
        (information(code)[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first.map { SecCertificateCopyData($0) as Data }
    }

    private static func information(_ code: SecStaticCode) -> [String: Any] {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess else { return [:] }
        return information as? [String: Any] ?? [:]
    }

    /// Goes through the app itself and everything in it, without following links.
    private static func eachFile(in app: URL, _ body: (_ path: String, _ status: stat) throws -> Void) throws {
        var paths = [app.path]
        while let path = paths.popLast() {
            var status = stat()
            guard lstat(path, &status) == 0 else { throw UpdateProblem("The downloaded update could not be read. Try again.") }
            try body(path, status)
            if status.st_mode & S_IFMT == S_IFDIR {
                paths += try FileManager.default.contentsOfDirectory(atPath: path).map { path + "/" + $0 }
            }
        }
    }

    /// Files may come and go meanwhile.
    private static func size(of folder: URL) -> Int {
        var size = 0
        for case let file as URL in FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) ?? .init() {
            size += (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        }
        return size
    }

    private static func status(_ url: URL) -> stat? {
        var status = stat()
        return lstat(url.path, &status) == 0 ? status : nil
    }

    private static func run(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    /// Waits in a process of its own until the process `pid` has ended, deletes the old app and opens the new one.
    /// More than once if needed: right after the end macOS may still take the app for running, and then refuses to open it.
    /// The running program is in that folder, so it cannot go earlier. After `patience` steps of 0.2 s the app is no longer opened by itself,
    /// and it is only looked at every `pause` seconds.
    static func reopen(_ app: URL, deleting folder: URL, after pid: Int32 = getpid(), with opener: String = "/usr/bin/open",
                       patience: Int = 3000, pause: Int = 30) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Ten minutes: quitting first finishes what was recorded.
        process.arguments = ["-c", """
        n=0
        while kill -0 "$1" 2>/dev/null; do
          if [ $n -lt "$5" ]; then sleep 0.2; n=$((n + 1)); else sleep "$6"; fi
        done
        /bin/rm -rf "$2"
        [ $n -lt "$5" ] || exit 0
        for pause in 1 2 4 8; do
          "$4" "$3" && exit 0
          sleep $pause
        done
        exec "$4" "$3"
        """, "sh", String(pid), folder.path, app.path, opener, String(patience), String(pause)]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}
