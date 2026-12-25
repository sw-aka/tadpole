import Foundation

/// The one speech model that Tadpole uses, pinned to an exact file.
public struct SpeechModel: Equatable, Sendable {
    public var title: String
    public var fileName: String
    public var url: URL
    public var size: Int64
    public var sha256: String
    public var license: URL

    public init(title: String, fileName: String, url: URL, size: Int64, sha256: String, license: URL) {
        self.title = title
        self.fileName = fileName
        self.url = url
        self.size = size
        self.sha256 = sha256
        self.license = license
    }

    public static let parakeet = SpeechModel(
        title: "Parakeet Unified (English)",
        fileName: "parakeet-unified-en-0.6b-Q8_0.gguf",
        url: URL(string: "https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf/resolve/843b1b175ace04f5a89d379c79e2518c0d065b25/parakeet-unified-en-0.6b-Q8_0.gguf")!,
        size: 731_357_568,
        sha256: "4b50b6dd862bf6e346929aaf4f5eaacec003bfa3f56462d6c874b41ef2f38795",
        license: URL(string: "https://www.nvidia.com/en-us/agreements/enterprise-software/nvidia-open-model-license/")!)
}
