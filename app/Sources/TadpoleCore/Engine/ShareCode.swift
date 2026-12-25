import Foundation

/// Everything another Mac needs to use this one as its server. A secret, because it has the token.
public struct ShareCode: Equatable, Sendable {
    public var name: String
    public var addresses: [String]
    public var port: Int
    public var token: String
    public var fingerprint: String

    public init(name: String, addresses: [String], port: Int, token: String, fingerprint: String) {
        self.name = Self.clean(name)
        self.addresses = addresses
        self.port = port
        self.token = token
        self.fingerprint = fingerprint
    }

    /// The other Mac refuses names with invisible characters, which some emoji and languages have, and empty ones.
    private static func clean(_ name: String) -> String {
        let visible = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(200)
        let name = String(String.UnicodeScalarView(visible)).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Mac" : name
    }

    private struct Content: Codable { var n: String, a: [String], p: Int, t: String, f: String }
    private static let prefix = "tadpole1."

    public var text: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Strings and one number: this cannot fail.
        let data = try! encoder.encode(Content(n: name, a: addresses, p: port, t: token, f: fingerprint))
        return Self.prefix + Self.base64(data)
    }

    /// Mail and chat programs break long lines, so line breaks do not matter. Everything else has to be exact.
    public init(_ text: String) throws {
        let code = text.trimmingCharacters(in: .whitespacesAndNewlines).filter { !$0.isNewline }
        guard !code.isEmpty else { throw Failure.local("Paste the code from the other Mac first.") }
        guard code.hasPrefix(Self.prefix) else {
            if code.range(of: "^tadpole[0-9]+\\.", options: .regularExpression) != nil {
                throw Failure.local("This code is from a newer version of Tadpole. Update Tadpole on this Mac.")
            }
            throw Failure.local("This is not a Tadpole code. It starts with \(Self.prefix)")
        }
        let body = String(code.dropFirst(Self.prefix.count))
        let damaged = Failure.local("The code is damaged or incomplete. Copy it again.")
        var base = body.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base += String(repeating: "=", count: (4 - base.count % 4) % 4)
        // Encoding it again finds foreign characters, padding and left over bits.
        guard body.count <= 8192, let data = Data(base64Encoded: base), Self.base64(data) == body,
              let keys = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?.keys, Set(keys) == ["n", "a", "p", "t", "f"],
              let content = try? JSONDecoder().decode(Content.self, from: data) else { throw damaged }
        name = content.n.trimmingCharacters(in: .whitespacesAndNewlines)
        addresses = content.a
        port = content.p
        token = content.t
        fingerprint = content.f.lowercased()
        guard Self.isHex(token) else { throw damaged }
        guard server.isValid else {
            guard addresses.allSatisfy({ PrivateNetwork.kind($0) != nil }) else {
                throw Failure.local("The code has an address outside of private networks, so Tadpole does not use it.")
            }
            throw damaged
        }
    }

    public var server: RemoteServer { RemoteServer(name: name, addresses: addresses, port: port, fingerprint: fingerprint) }

    private static func base64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func isHex(_ text: String) -> Bool { text.utf8.count == 64 && text.utf8.allSatisfy { Character(UnicodeScalar($0)).isHexDigit } }

    static func newToken() -> String {
        var random = SystemRandomNumberGenerator()
        return (0..<4).map { _ in String(format: "%016llx", random.next() as UInt64) }.joined()
    }
}

/// Another Mac that runs Tadpole. Its token is kept apart, in a private file.
public struct RemoteServer: Equatable, Codable, Sendable {
    public var name: String
    public var addresses: [String]
    public var port: Int
    public var fingerprint: String

    public init(name: String, addresses: [String], port: Int, fingerprint: String) {
        self.name = name
        self.addresses = addresses
        self.port = port
        self.fingerprint = fingerprint
    }

    /// Checked for a code and for the saved file: neither may send audio to a public address.
    var isValid: Bool {
        !name.isEmpty && name.count <= 200 && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            && (1...16).contains(addresses.count) && addresses.allSatisfy { PrivateNetwork.kind($0) != nil }
            && (1...65535).contains(port) && ShareCode.isHex(fingerprint)
    }
}
