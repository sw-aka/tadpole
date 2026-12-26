import Combine
import Foundation
import TadpoleCore

/// A share code from another Mac on its way in. The code is a password, so it is dropped as soon as it was used.
@MainActor
final class CodeEntry: ObservableObject {
    @Published var code: String { didSet { if code != oldValue { problem = nil } } }
    @Published private(set) var isConnecting: Bool
    @Published private(set) var problem: String?
    private let connect: @MainActor (String) async throws -> Void

    init(code: String = "", isConnecting: Bool = false, problem: String? = nil, connect: @escaping @MainActor (String) async throws -> Void) {
        self.code = code
        self.isConnecting = isConnecting
        self.problem = problem
        self.connect = connect
    }

    private var trimmed: String { code.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canConnect: Bool { !isConnecting && !trimmed.isEmpty }

    /// Its form must not go away now.
    var isInUse: Bool { isConnecting || !code.isEmpty || problem != nil }

    func submit() async {
        guard canConnect else { return }
        problem = nil
        isConnecting = true
        defer { isConnecting = false }
        do {
            try await connect(trimmed)
            code = ""
        } catch Failure.wrongToken {
            // It has never accepted this Mac, so the usual words would be wrong.
            problem = "The other Mac did not accept this code. Copy it there again."
        } catch { problem = Failure(error).message }
    }

    /// The window closes.
    func forget() { if !isConnecting { code = "" } }
}
