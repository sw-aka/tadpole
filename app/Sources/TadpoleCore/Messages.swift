import Foundation

/// Messages between the app and its server, protocol version 1.
public enum ClientMessage: Equatable {
    case start(id: UUID)
    case finish(samples: Int)
    case cancel

    public var json: String {
        switch self {
        case .start(let id): return "{\"type\":\"start\",\"id\":\"\(id.uuidString.lowercased())\"}"
        case .finish(let samples): return "{\"type\":\"finish\",\"samples\":\(samples)}"
        case .cancel: return "{\"type\":\"cancel\"}"
        }
    }

    /// Binary audio frame: 8-byte little endian sample offset, then PCM16.
    public static func audio(offset: Int, pcm: Data) -> Data {
        var data = Data(capacity: 8 + pcm.count)
        withUnsafeBytes(of: UInt64(offset).littleEndian) { data.append(contentsOf: $0) }
        data.append(pcm)
        return data
    }
}

/// Everything the server can send, on the socket or as lines of an upload response.
public enum ServerMessage: Equatable {
    case ready(received: Int, modelLoaded: Bool)
    case rewind(received: Int)
    case partial(received: Int, processed: Int, text: String)
    case progress(processed: Int, total: Int)
    case final(text: String, samples: Int)
    case error(code: String, message: String, retryable: Bool)
    /// A type this version does not know. Ignored, so the server can add messages.
    case unknown

    private struct Raw: Decodable {
        var type: String
        var received, processed, total, samples: Int?
        var model_loaded, retryable: Bool?
        var text, code, message: String?
    }

    public init?(_ data: Data) {
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else { return nil }
        switch raw.type {
        case "ready": self = .ready(received: max(0, raw.received ?? 0), modelLoaded: raw.model_loaded ?? true)
        case "rewind": self = .rewind(received: max(0, raw.received ?? 0))
        case "partial": self = .partial(received: raw.received ?? 0, processed: raw.processed ?? 0, text: raw.text ?? "")
        case "progress": self = .progress(processed: raw.processed ?? 0, total: raw.total ?? 0)
        case "final":
            guard let text = raw.text else { return nil }
            self = .final(text: text, samples: raw.samples ?? 0)
        case "error": self = .error(code: raw.code ?? "internal", message: raw.message ?? "", retryable: raw.retryable ?? false)
        default: self = .unknown
        }
    }
}

public struct ServerErrorBody: Decodable {
    public struct Detail: Decodable { public var code: String?; public var message: String? }
    public var error: Detail
}
