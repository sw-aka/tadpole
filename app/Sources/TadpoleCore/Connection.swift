import Foundation

/// Where the audio of one recording goes.
public struct Route: Sendable {
    public var client: ServerClient
    /// This Mac, because the server that the user chose cannot be reached.
    public var isStandIn: Bool
    public init(_ client: ServerClient, isStandIn: Bool = false) {
        self.client = client
        self.isStandIn = isStandIn
    }
}

/// Tells dictations where to send their audio. `Engines` is the one of the app.
public protocol Connection: Sendable {
    /// May take a moment to find out whether the server is there. The recording runs meanwhile.
    func route() async throws -> Route
    /// This Mac, if it can do the work when the server goes away.
    func standIn() async -> ServerClient?
}

/// Always the same server, for tests and the developer mode.
public struct FixedConnection: Connection {
    private let client: ServerClient?
    private let mac: ServerClient?

    public init(_ client: ServerClient?, standIn: ServerClient? = nil) {
        self.client = client
        mac = standIn
    }

    public func route() throws -> Route {
        guard let client else { throw Failure.notConfigured }
        return Route(client)
    }

    public func standIn() -> ServerClient? { mac }
}
