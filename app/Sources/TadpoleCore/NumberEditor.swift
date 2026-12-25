import Combine
import Foundation

/// A number while it is being typed. It takes effect with `commit`, when typing is finished, so "1" on the
/// way to "14" deletes nothing. The window commits it too, because a closing window does not end the editing.
@MainActor
public final class NumberEditor: ObservableObject {
    @Published public var text = "" { didSet { if text != oldValue, !isShowing { hint = parsed == nil ? rangeText : nil } } }
    /// The allowed range, while or after something else was typed.
    @Published public private(set) var hint: String?
    /// Why the number could not be saved.
    @Published public private(set) var problem: String?
    /// nil as long as it is not known.
    @Published public private(set) var value: Int?

    public let range: ClosedRange<Int>
    private let save: @MainActor (Int) async throws -> Int
    private var isShowing = false
    private var saving: Task<Void, Never>?
    private var count = 0
    /// The last value known to be saved. `value` is ahead of it while a save is running.
    private var saved: Int?

    public init(_ value: Int? = nil, range: ClosedRange<Int>, save: @escaping @MainActor (Int) async throws -> Int) {
        self.range = range
        self.save = save
        self.value = value
        saved = value
        text = value.map(String.init) ?? ""
    }

    public var rangeText: String { "\(range.lowerBound) to \(range.upperBound)" }

    private var parsed: Int? { Int(text.trimmingCharacters(in: .whitespaces)).flatMap { range.contains($0) ? $0 : nil } }

    /// Shows a value from elsewhere, but does not disturb the user while typing.
    public func show(_ new: Int?) {
        let isEdited = value != nil && text != value.map(String.init)
        value = new
        saved = new
        if !isEdited || new == nil { display() }
    }

    private func display() {
        isShowing = true
        text = value.map(String.init) ?? ""
        isShowing = false
    }

    /// Saves what is typed. Anything that is not allowed goes back to the old number, and the hint stays.
    public func commit() {
        guard value != nil else { return }
        guard let new = parsed else { return display() }
        let isNew = new != value
        value = new
        display()
        guard isNew else { return }
        problem = nil
        count += 1
        let number = count, previous = saving
        saving = Task {
            await previous?.value
            do {
                saved = try await save(new)
                if number == count { show(saved) }
            } catch {
                guard number == count else { return }
                problem = "Not saved. \(Failure(error).message)"
                show(saved)
            }
        }
    }

    /// The page or window goes away. The hint has nothing more to explain when it comes back.
    public func leave() {
        commit()
        hint = nil
    }

    /// Commits and waits until it is saved.
    public func flush() async {
        commit()
        await saving?.value
    }
}
