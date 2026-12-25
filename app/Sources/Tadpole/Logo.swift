import AppKit
import TadpoleCore

/// The tadpole of the app icon, for the menu bar. Drawn from the same path as `packaging/icon/make-icon.swift`.
enum Logo {
    static let menuBar = picture(isTemplate: true) { draw(.black, height: 15, x: 9) }

    /// Red, with three bars cut out of the head. Not a template: the menu bar would paint over the red.
    static func recording(_ bars: VoiceBars) -> NSImage {
        picture(isTemplate: false) {
            // Both put the sides of the bars exactly between two pixels.
            let middle = isSharp ? 9.25 : 9, width = isSharp ? 1.5 : 2
            draw(.systemRed, height: 17, x: middle)
            for (index, height) in bars.heights.enumerated() {
                cut(NSRect(x: middle + Double(index - 1) * 3 - width / 2, y: headY - height / 2, width: width, height: height))
            }
        }
    }

    static let dotSteps = 10

    /// The normal colour, with three dots that light up in turn. Without a step, all of them are there.
    static func transcribing(step: Int?) -> NSImage {
        picture(isTemplate: true) {
            draw(.black, height: 17, x: 9)
            let top = isSharp ? headY - 1 : 5
            for index in 0..<3 {
                let turn = step.map { 2 * .pi * Double($0) / Double(dotSteps) - Double(index) * 1.1 }
                cut(NSRect(x: 8 + Double(index - 1) * 3, y: top, width: 2, height: 2), strength: turn.map { 0.7 + 0.3 * sin($0) } ?? 1)
            }
        }
    }

    /// The middle of the head when the tadpole is 17 points high.
    private static let headY = 6.5

    /// At least 2 pixels for each point.
    private static var isSharp: Bool { NSGraphicsContext.current!.cgContext.userSpaceToDeviceSpaceTransform.a >= 2 }

    private static func picture(isTemplate: Bool, _ draw: @escaping () -> Void) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            draw()
            return true
        }
        image.isTemplate = isTemplate
        return image
    }

    private static func draw(_ colour: NSColor, height: Double, x: Double) {
        // The path is 48 x 68 units, with its middle at (50, 52).
        let scale = height / 68
        let context = NSGraphicsContext.current!.cgContext
        context.saveGState()
        context.translateBy(x: x - 50 * scale, y: 9 - 52 * scale)
        context.scaleBy(x: scale, y: scale)
        colour.setFill()
        path.fill()
        context.restoreGState()
    }

    /// Takes away what is there, so the menu bar shows through.
    private static func cut(_ rect: NSRect, strength: Double = 1) {
        let context = NSGraphicsContext.current!.cgContext
        context.saveGState()
        context.setBlendMode(.destinationOut)
        context.setFillColor(gray: 0, alpha: strength)
        let radius = min(rect.width, rect.height) / 2
        context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.fillPath()
        context.restoreGState()
    }

    /// y points down.
    private static var path: NSBezierPath {
        func point(_ x: Double, _ y: Double) -> NSPoint { NSPoint(x: x, y: y) }
        let path = NSBezierPath()
        path.move(to: point(50, 18))
        path.curve(to: point(74, 43), controlPoint1: point(64, 18), controlPoint2: point(74, 28.5))
        path.curve(to: point(40, 85), controlPoint1: point(74, 63), controlPoint2: point(60, 79))
        path.curve(to: point(37.5, 79.5), controlPoint1: point(36.5, 86), controlPoint2: point(34.5, 81.5))
        path.curve(to: point(51.5, 64.5), controlPoint1: point(45, 75), controlPoint2: point(50, 70))
        path.curve(to: point(26, 41.5), controlPoint1: point(37, 65), controlPoint2: point(26, 55.5))
        path.curve(to: point(50, 18), controlPoint1: point(26, 28), controlPoint2: point(36.5, 18))
        path.close()
        return path
    }
}
