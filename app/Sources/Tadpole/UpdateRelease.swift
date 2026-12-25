import Foundation

/// A public release number, MAJOR.MINOR.PATCH. Development builds have none.
struct ReleaseVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    let major: Int, minor: Int, patch: Int

    /// Strict, because the version becomes part of a download address.
    init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ part in
            (1...6).contains(part.utf8.count) && part.utf8.allSatisfy { (48...57).contains($0) } && (part == "0" || part.first != "0")
        }) else { return nil }
        major = Int(parts[0])!; minor = Int(parts[1])!; patch = Int(parts[2])!
    }

    var description: String { "\(major).\(minor).\(patch)" }
    static func < (a: Self, b: Self) -> Bool { (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch) }
}

/// The GitHub repository whose releases a build updates from.
struct ReleaseRepository: Equatable, Sendable {
    let name: String
    /// Only tests use other addresses.
    var web = URL(string: "https://github.com")!
    var api = URL(string: "https://api.github.com")!

    /// OWNER/NAME, set when the app is packaged.
    init?(_ name: String) {
        guard name.utf8.count <= 140, name.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9][A-Za-z0-9._-]*/#) != nil else { return nil }
        self.name = name
    }

    private var releases: URL { web.appendingPathComponent("\(name)/releases") }
    /// Redirects to the page of the newest release. Unlike GitHub's API it has no hourly limit per address, which
    /// people behind one VPN server share.
    var latest: URL { releases.appendingPathComponent("latest") }
    func page(_ version: ReleaseVersion) -> URL { releases.appendingPathComponent("tag/v\(version)") }
    func archive(_ version: ReleaseVersion) -> URL { releases.appendingPathComponent("download/v\(version)/Tadpole-\(version).zip") }
    func checksum(_ version: ReleaseVersion) -> URL { releases.appendingPathComponent("download/v\(version)/Tadpole-\(version).zip.sha256") }
    func notes(_ version: ReleaseVersion) -> URL { api.appendingPathComponent("repos/\(name)/releases/tags/v\(version)") }

    /// Reads the version from the address that `latest` redirects to.
    func version(at address: URL) -> ReleaseVersion? {
        let tag = address.lastPathComponent
        guard tag.hasPrefix("v"), let version = ReleaseVersion(String(tag.dropFirst())), address.absoluteString == page(version).absoluteString else { return nil }
        return version
    }
}

/// What the user reads when an update does not work.
struct UpdateProblem: LocalizedError, Equatable {
    var errorDescription: String?
    init(_ text: String) { errorDescription = text }
}
