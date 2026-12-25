// Draws the app icon, a red tadpole on a white tile, in every size macOS wants.
import AppKit

func point(_ x: Double, _ y: Double) -> NSPoint { NSPoint(x: x, y: y) }

/// Also in Logo.swift, for the menu bar.
let logo: NSBezierPath = {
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
}()

func render(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSColor(srgbRed: 0.988, green: 0.988, blue: 0.996, alpha: 1).setFill()
    tile.fill()
    // Without an edge, the white tile would be lost on a white window.
    NSColor(white: 0, alpha: 0.12).setStroke()
    tile.lineWidth = max(3, 1024 / CGFloat(pixels) * 0.75)
    tile.stroke()
    // The path fills 100 units with y down, like the logo in Penpot. The tile is those 100 units.
    context.cgContext.translateBy(x: 100, y: 924)
    context.cgContext.scaleBy(x: 8.24, y: -8.24)
    NSColor(srgbRed: 0xE8 / 255, green: 0x43 / 255, blue: 0x2E / 255, alpha: 1).setFill()
    logo.fill()
    context.flushGraphics()
    return rep.representation(using: .png, properties: [:])!
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try render(size).write(to: out.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(size * 2).write(to: out.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
