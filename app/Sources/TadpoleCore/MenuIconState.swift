import Foundation

/// What the menu bar icon says.
public enum MenuIconState: Equatable, Sendable {
    case idle, recording, transcribing, finishing, problem

    /// Red always means that the microphone is on, so recording comes first.
    public init(isRecording: Bool, isProcessing: Bool, isFinishing: Bool = false, hasProblem: Bool) {
        self = isRecording ? .recording : isProcessing ? (isFinishing ? .finishing : .transcribing) : hasProblem ? .problem : .idle
    }

    public var label: String {
        switch self {
        case .idle: "Tadpole"
        case .recording: "Tadpole, recording"
        case .transcribing: "Tadpole, transcribing"
        case .finishing: "Tadpole, finishing"
        case .problem: "Tadpole, shortcut not available"
        }
    }
}

/// The three bars in the head of the tadpole. They follow the voice, the outer ones a moment later.
public struct VoiceBars: Equatable, Sendable {
    /// In points. The outer bars stay shorter, because the head is round. In silence all of them are still longer than
    /// the dots for transcribing, so the two differ without colour.
    static let outer = 2.5...5.0, middle = 4.0...7.5
    /// For Reduce Motion.
    public static let still = VoiceBars(left: 4, centre: 6.5, right: 4)

    public private(set) var left = outer.lowerBound, centre = middle.lowerBound, right = outer.lowerBound
    private var last = 0.0

    public init() {}
    private init(left: Double, centre: Double, right: Double) { (self.left, self.centre, self.right) = (left, centre, right) }

    /// `amplitude` from 0 to 1, as in the voice line.
    public mutating func follow(_ amplitude: Double) {
        left = Self.height(last, Self.outer)
        centre = Self.height(amplitude, Self.middle)
        right = Self.height((last + amplitude) / 2, Self.outer)
        last = amplitude
    }

    /// In steps of a pixel at 2x, so that small changes draw nothing. A normal voice reaches about 0.6 and gets most of the way.
    private static func height(_ amplitude: Double, _ range: ClosedRange<Double>) -> Double {
        let part = min(1, max(0, amplitude) / 0.75)
        return ((range.lowerBound + (range.upperBound - range.lowerBound) * part) * 2).rounded() / 2
    }

    public var heights: [Double] { [left, centre, right] }
}
