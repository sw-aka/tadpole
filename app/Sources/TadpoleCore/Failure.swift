import Foundation

/// Why something with the server did not work, in words for the user.
public enum Failure: Error, Equatable, Sendable {
    /// Neither a model nor a server.
    case notConfigured
    /// The speech helper on this Mac is starting, or has stopped and starts again.
    case helperNotReady
    case wrongToken
    case refused
    case unreachable
    case hostNotFound
    case localNetworkBlocked
    case insecureBlocked
    case notOurServer
    /// Not the certificate from the code. Nothing was sent.
    case wrongCertificate
    case connectionLost
    case timedOut
    case busy
    case server(code: String, message: String)
    case local(String)
    case cancelled

    static let incomplete = Failure.server(code: "incomplete", message: "The result did not cover the whole recording.")

    public var message: String {
        switch self {
        case .notConfigured: return "The speech model is not here yet. See the Transcription page."
        case .helperNotReady: return "The speech helper on this Mac does not answer. Tadpole starts it again if it stopped. Try again in a moment."
        case .wrongToken: return "The other Mac no longer accepts this one. Connect it again with a new code."
        case .refused: return "The connection was refused. Check that Tadpole runs on the other Mac and that sharing is on there."
        case .unreachable: return "The other Mac cannot be reached. Check that it is on, that Tadpole runs there, and that both are in the same network."
        case .hostNotFound: return "The other Mac was not found. Check that it is on and that both are in the same network."
        case .localNetworkBlocked: return "macOS blocks local network access for Tadpole. Allow it in System Settings > Privacy & Security > Local Network."
        case .insecureBlocked: return "Tadpole only uses encrypted connections to other devices. Connect the other Mac with its code."
        case .notOurServer: return "Something answered, but it is not Tadpole. Check that Tadpole runs on the other Mac and that sharing is on there."
        case .wrongCertificate: return "The device at this address is not the Mac from your code, so nothing was sent. If you set that Mac up again, connect it with a new code."
        case .connectionLost: return "The connection was lost. Try again."
        case .timedOut: return "There was no answer in time. Try again in a moment."
        case .busy: return "Too many recordings at the same time. Try again in a moment."
        case .server(_, let message): return message.isEmpty ? "The transcription failed." : "The transcription failed: \(message)"
        case .local(let message): return message
        case .cancelled: return "Cancelled."
        }
    }

    /// For the box while recording, if waiting does not help. The recording goes on, and can be transcribed later.
    public var note: String {
        switch self {
        case .notConfigured: return "No speech model, see Tadpole"
        case .wrongToken: return "Refused, see Tadpole"
        case .insecureBlocked, .notOurServer, .wrongCertificate: return "Wrong Mac, see Tadpole"
        default: return "Cannot connect, see Tadpole"
        }
    }

    /// Whether trying again soon can help.
    public var mayPass: Bool { [.busy, .connectionLost, .refused, .unreachable, .timedOut, .hostNotFound, .helperNotReady].contains(self) }

    /// The server is not there, so this Mac may do its work. Another device at its address counts as that too:
    /// in a foreign network, a local address belongs to someone else.
    public var isAway: Bool {
        [.connectionLost, .refused, .unreachable, .timedOut, .hostNotFound, .localNetworkBlocked, .notOurServer, .wrongCertificate].contains(self)
    }

    public init(_ error: Error) {
        if let failure = error as? Failure { self = failure; return }
        if error is CancellationError { self = .cancelled; return }
        let ns = error as NSError
        // URLSession hides a Local Network block in the underlying path reason.
        if Self.mentionsLocalNetworkDenied(ns) { self = .localNetworkBlocked; return }
        guard ns.domain == NSURLErrorDomain else {
            if ns.domain == NSPOSIXErrorDomain {
                switch Int32(ns.code) {
                case ECONNREFUSED: self = .refused
                case ETIMEDOUT, EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN: self = .unreachable
                default: self = .connectionLost
                }
            } else {
                self = .local(error.localizedDescription)
            }
            return
        }
        switch ns.code {
        case NSURLErrorCannotConnectToHost: self = .refused
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: self = .hostNotFound
        case NSURLErrorTimedOut, NSURLErrorNotConnectedToInternet: self = .unreachable
        case NSURLErrorAppTransportSecurityRequiresSecureConnection: self = .insecureBlocked
        case NSURLErrorCancelled: self = .cancelled
        case NSURLErrorBadServerResponse, NSURLErrorCannotParseResponse: self = .notOurServer
        default: self = .connectionLost
        }
    }

    private static func mentionsLocalNetworkDenied(_ error: NSError) -> Bool {
        if let path = error.userInfo["_NSURLErrorNWPathKey"], "\(path)".localizedCaseInsensitiveContains("local network") { return true }
        if let inner = error.userInfo[NSUnderlyingErrorKey] as? NSError { return mentionsLocalNetworkDenied(inner) }
        return false
    }
}
