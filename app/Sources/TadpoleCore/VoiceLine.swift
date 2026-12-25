import Combine
import Foundation

/// The line that follows the voice. It rises within about 60 ms and falls within about 260 ms.
public struct VoiceLine: Equatable, Sendable {
    /// 0 is a flat line, 1 the loudest voice.
    public private(set) var amplitude = 0.0
    public private(set) var phase = 0.0
    private var target = 0.0
    /// What counts as a silent room. Follows the quietest sound at once and noise that stays only slowly.
    private var floor = 0.12
    private var age = 0.0

    public init() {}

    public var isFlat: Bool { amplitude == 0 && target == 0 }
    /// For Reduce Motion, which shows one still wave instead.
    public var isSpeaking: Bool { amplitude > 0.06 }

    /// `loudness` from 0 to 1, for the last `seconds` of sound.
    public mutating func hear(_ loudness: Float, seconds: Double) {
        let level = Double(loudness)
        floor = level < floor ? level : min(level, 0.35, floor + 0.03 * seconds)
        let threshold = floor + 0.1
        // Raised a little, so that a normal voice moves the line clearly.
        target = pow(max(0, (level - threshold) / (1 - threshold)), 0.7)
        age = 0
    }

    public mutating func advance(_ seconds: Double) {
        age += seconds
        // A microphone that hangs says nothing any more.
        if age > 0.3 { target = 0 }
        amplitude += (target - amplitude) * (1 - exp(-seconds / (target > amplitude ? 0.06 : 0.26)))
        if target == 0, amplitude < 0.01 { amplitude = 0 }
        phase += seconds * 5.2
    }

    /// The height of the curve at `x`. Flat at both ends.
    public static func wave(_ x: Double, width: Double, height: Double, phase: Double) -> Double {
        guard height > 0, x > 0, x < width else { return 0 }
        return height * pow(sin(.pi * x / width), 0.9) * (0.7 * sin(x / 9 + phase) * (0.62 + 0.38 * sin(x / 31 + phase * 0.6)) + 0.3 * sin(x / 15 - phase * 1.3))
    }

    /// The curve in a box of this width, around y = 0. `check` from 0 to 1 bends it into a check mark.
    public static func points(width: Double, height: Double, phase: Double, check: Double = 0) -> [CGPoint] {
        let count = 56
        return (0...count).map { index in
            let u = Double(index) / Double(count)
            var x = u * width, y = 0.0
            if height > 0 { y = wave(x, width: width, height: height, phase: phase) }
            if check > 0 {
                // Down for a third of the way, then up.
                let short = 5.66, way = u * (short + 12.04)
                let end = way < short ? (x: 1 + way * 0.707, y: 0.5 + way * 0.707) : (x: 5 + (way - short) * 0.664, y: 4.5 - (way - short) * 0.747)
                x += (end.x - x) * check
                y += (end.y - y) * check
            }
            return CGPoint(x: x, y: y)
        }
    }
}

/// Moves the voice line, at most 30 times a second and only while there is something to move.
@MainActor
public final class VoiceMeter: ObservableObject {
    public static let framesPerSecond = 30.0
    @Published public private(set) var line = VoiceLine()
    /// Not published, so that a silent room redraws nothing.
    private var next = VoiceLine()
    private var timer: Timer?
    private var last: TimeInterval = 0
    public init() {}

    public func hear(_ loudness: Float, seconds: Double) {
        next.hear(loudness, seconds: seconds)
        guard timer == nil, !next.isFlat else { return }
        last = uptime()
        let timer = Timer(timeInterval: 1 / Self.framesPerSecond, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = uptime()
                self.advance(min(0.1, now - self.last))
                self.last = now
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// The recording is over: the line settles flat.
    public func settle() { next.hear(0, seconds: 0) }

    public func reset() {
        timer?.invalidate()
        timer = nil
        next = VoiceLine()
        if line != next { line = next }
    }

    func advance(_ seconds: Double) {
        next.advance(seconds)
        line = next
        if next.isFlat {
            timer?.invalidate()
            timer = nil
        }
    }
}
