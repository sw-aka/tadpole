import Foundation

/// Command line options for testing, and two that Tadpole's own files use. They are not shown anywhere in the app.
///
///     Tadpole --feed talk.wav --server 127.0.0.1:18780 --token-file token
///         plays the file through the real recording and streaming path without any window, prints the result
///     Tadpole --test-microphone talk.wav --data-dir dir [--server ...] [--token-file ...]
///         the app with a file in place of the microphone, its own data folder, and never the shortcut
///     --helper target/release/tadpole-server --model model.gguf
///         in place of --server, for both: runs this speech helper with this model, without a bundle or a download
///
/// Anything it does not understand is an error, so that a typing mistake can never start the real app.
public struct DeveloperOptions: Equatable {
    public enum Mode: Equatable { case app, feed(URL), testMicrophone(URL), removeLoginItem, applyDictationKey }

    public struct Problem: Error, LocalizedError, Equatable {
        public var errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    public private(set) var mode = Mode.app
    public private(set) var dataDirectory: URL?
    public private(set) var server: ServerAddress?
    public private(set) var token: String?
    public private(set) var helper: URL?
    public private(set) var model: URL?
    public private(set) var speed = 1.0

    public init(_ arguments: [String]) throws {
        var rest = arguments[...]
        var names: [String] = []
        while let name = rest.popFirst() {
            // macOS and Xcode add these on their own.
            if name.hasPrefix("-psn_") { continue }
            if name.hasPrefix("-NS") || name.hasPrefix("-Apple") {
                if let value = rest.first, !value.hasPrefix("-") { rest.removeFirst() }
                continue
            }
            guard !names.contains(name) else { throw Problem("\(name) is given twice") }
            names.append(name)
            if name == "--remove-login-item" { try use(.removeLoginItem); continue }
            if name == "--apply-dictation-key" { try use(.applyDictationKey); continue }
            guard ["--feed", "--test-microphone", "--data-dir", "--server", "--token-file", "--helper", "--model", "--speed"].contains(name) else {
                throw Problem("unknown option \(name)")
            }
            guard let value = rest.popFirst(), !value.isEmpty, !value.hasPrefix("--") else { throw Problem("\(name) needs a value") }
            switch name {
            case "--feed": try use(.feed(try Self.file(name, value)))
            case "--test-microphone": try use(.testMicrophone(try Self.file(name, value)))
            case "--data-dir": dataDirectory = URL(fileURLWithPath: value, isDirectory: true)
            case "--server":
                guard let address = ServerAddress(value) else { throw Problem("\(value) is not a server address") }
                guard address.host == ServerAddress.loopback else { throw Problem("--server only works with 127.0.0.1") }
                server = address
            case "--token-file":
                guard let text = try? String(contentsOf: try Self.file(name, value), encoding: .utf8) else { throw Problem("cannot read \(value)") }
                token = text.trimmingCharacters(in: .whitespacesAndNewlines)
            case "--helper": helper = try Self.file(name, value)
            case "--model": model = try Self.file(name, value)
            default:
                guard let number = Double(value), number > 0, number <= 1000 else { throw Problem("--speed needs a number above 0") }
                speed = number
            }
        }
        if server != nil, helper != nil || model != nil { throw Problem("--server does not go with --helper or --model") }
        switch mode {
        case .app, .removeLoginItem, .applyDictationKey:
            let extra = names.first { !["--remove-login-item", "--apply-dictation-key"].contains($0) }
            if let extra { throw Problem("\(extra) needs --feed or --test-microphone") }
        case .testMicrophone:
            guard dataDirectory != nil else { throw Problem("--test-microphone needs --data-dir") }
            if names.contains("--speed") { throw Problem("--speed only works with --feed") }
        case .feed: break
        }
    }

    /// The data folder of the app.
    public var paths: Paths { dataDirectory.map { Paths(root: $0) } ?? .standard }

    /// The server from the command line. It is used for everything then, whatever the app has set up.
    public var connection: FixedConnection? { server.map { FixedConnection(ServerClient(address: $0, token: token ?? "")) } }

    @MainActor
    public func engines(paths: Paths, defaults: UserDefaults) -> Engines {
        Engines(models: model.map { ModelStore(using: $0) } ?? ModelStore(folder: paths.models), paths: paths, defaults: defaults, helper: helper ?? Engines.bundledHelper)
    }

    private mutating func use(_ mode: Mode) throws {
        guard self.mode == .app else { throw Problem("only one of --feed, --test-microphone, --remove-login-item and --apply-dictation-key is possible") }
        self.mode = mode
    }

    private static func file(_ name: String, _ path: String) throws -> URL {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue, access(path, R_OK) == 0 else {
            throw Problem("\(name): cannot read \(path)")
        }
        return URL(fileURLWithPath: path)
    }
}
