import Foundation

/// The red recording light. Alone it is the logo, a small tadpole with its tail curled down. Next to the voice line it
/// turns, reaches for the line and becomes its end. One movement from 0 (alone) to 1 (joined), which also runs backwards.
/// Coordinates are points around the centre of the head, y down, with the line to the left.
public enum TadpoleShape {
    public static let radius = 4.15
    /// Where the tail ends and the line begins once they are joined, counted from the centre of the head.
    public static let tip = 10.5
    /// Where the line ends while the tadpole is alone.
    public static let apart = 14.0
    private static let turned = 7.6
    /// How far the red runs into the line.
    public static let run = 7.0

    public static let joining = 0.9, parting = 0.75
    /// The line draws itself towards the tadpole when the box comes.
    public static let drawing = (delay: 0.35, seconds: 0.95)
    /// The line comes back after a note, or makes room for one.
    public static let returning = 0.85, leaving = 0.45

    public struct Pose: Equatable, Sendable {
        /// Each from 0 to 1. The tail points at the line; it has reached the line; the red has run into it.
        public let turn, reach, flow: Double
    }

    public static func smooth(_ x: Double) -> Double {
        let x = min(1, max(0, x))
        return x * x * (3 - 2 * x)
    }

    /// The turn hands its speed to the reach, and the reach goes on as red running into the line.
    public static func pose(_ progress: Double) -> Pose {
        let s = smooth(progress), x = max(0, (s - 0.22) / 0.78)
        let first = tip - turned, way = x * x * (2 - x) * (first + run)
        return Pose(turn: 1 - pow(1 - min(1, s / 0.6), 2.2), reach: min(1, way / first), flow: min(1, max(0, (way - first) / run)))
    }

    /// The progress at which tail and line touch. Before it, there is a gap.
    public static let touch: Double = {
        var low = 0.0, high = 1.0
        for _ in 0..<40 {
            let middle = (low + high) / 2
            if pose(middle).reach < 1 { low = middle } else { high = middle }
        }
        return high
    }()

    /// Where the line ends, counted from the centre of the head. It meets the tail when that arrives.
    public static func lineEnd(_ progress: Double) -> Double {
        let x = min(1, max(0, progress / touch))
        return apart + (tip - apart) * (x + smooth(x)) / 2
    }

    /// How long the join waits, so that the tail and the line arrive together.
    /// `elapsed`: since the box came. `afterNote`: the line only now starts to come back.
    public static func joinDelay(elapsed: Double, afterNote: Bool) -> Double {
        max(0, (afterNote ? returning : 0) - touch * joining, drawing.delay + drawing.seconds - elapsed - touch * joining)
    }
    /// How long the line stays before it makes room for a note: until the tail has let go.
    public static let letGo = (1 - touch) * parting

    // MARK: Shape

    // Two curves of four points each: the outer edge from the head to the tip, and the inner edge back.
    private static let alone: [(Double, Double)] = [(4.15, 0.17), (4.15, 3.63), (1.73, 6.4), (-1.73, 7.44), (-2.16, 6.49), (-0.87, 5.7), (0, 4.84), (0.26, 3.9)]
    private static let facing: [(Double, Double)] = [(-2.07, 3.6), (-3.9, 2.55), (-5.6, 0.75), (-7.6, 0.55), (-7.6, -0.55), (-5.6, -0.75), (-3.9, -2.55), (-2.07, -3.6)]
    private static let reaching: [(Double, Double)] = [(-2.07, 3.6), (-4.3, 2.3), (-7.2, 1), (-tip, 1), (-tip, -1), (-7.2, -1), (-4.3, -2.3), (-2.07, -3.6)]

    /// Turning the angles, not the points, swings the tail around the head.
    private static func polar(_ point: (Double, Double)) -> (radius: Double, angle: Double) {
        let angle = atan2(point.1, point.0)
        return (hypot(point.0, point.1), angle < -0.02 ? angle + 2 * .pi : angle)
    }
    private static let polarAlone = alone.map(polar), polarFacing = facing.map(polar)

    /// The outline of the tail, without the head and without the round end. `bend` is the height of the voice line at
    /// that place; the tail follows it as far as it has reached the line.
    public static func tail(_ pose: Pose, bend: (Double) -> Double = { _ in 0 }) -> (outline: [CGPoint], tip: CGPoint, tipRadius: Double) {
        let points = alone.indices.map { index -> CGPoint in
            let a = polarAlone[index], b = polarFacing[index]
            let radius = a.radius + (b.radius - a.radius) * pose.turn, angle = a.angle + (b.angle - a.angle) * pose.turn
            return CGPoint(x: radius * cos(angle) + (reaching[index].0 - facing[index].0) * pose.reach,
                           y: radius * sin(angle) + (reaching[index].1 - facing[index].1) * pose.reach)
        }
        func bent(_ point: CGPoint) -> CGPoint { pose.reach > 0 ? CGPoint(x: point.x, y: point.y + pose.reach * bend(point.x)) : point }
        func curve(_ p: ArraySlice<CGPoint>) -> [CGPoint] {
            let p = Array(p), steps = 16
            return (0...steps).map { step in
                let t = Double(step) / Double(steps), u = 1 - t
                let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                return bent(CGPoint(x: a * p[0].x + b * p[1].x + c * p[2].x + d * p[3].x, y: a * p[0].y + b * p[1].y + c * p[2].y + d * p[3].y))
            }
        }
        let one = bent(points[3]), other = bent(points[4])
        return (curve(points[0...3]) + curve(points[4...7]), CGPoint(x: (one.x + other.x) / 2, y: (one.y + other.y) / 2), hypot(one.x - other.x, one.y - other.y) / 2)
    }
}
