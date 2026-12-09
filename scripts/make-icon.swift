// Renders the Pidstop app icon (Resources/AppIcon.icns) — run via scripts/build.sh.
// Usage: swift scripts/make-icon.swift <iconset-dir> [preview.png]
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "build/AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

func render(_ px: Int) -> Data? {
    let size = CGFloat(px)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high

    // macOS icon grid: 824/1024 squircle-ish rounded rect with a soft drop shadow.
    let inset = size * 0.098
    let rect = NSRect(x: inset, y: inset * 1.15, width: size - inset * 2, height: size - inset * 2)
    let radius = rect.width * 0.225
    let tile = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

    NSGraphicsContext.saveGraphicsState()
    let drop = NSShadow()
    drop.shadowColor = NSColor.black.withAlphaComponent(0.28)
    drop.shadowBlurRadius = size * 0.025
    drop.shadowOffset = NSSize(width: 0, height: -size * 0.012)
    drop.set()
    color(0xF2463A).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()

    // Warm orange → racing red.
    NSGradient(colors: [color(0xFFA145), color(0xFF6A3D), color(0xE8322F)],
               atLocations: [0, 0.5, 1], colorSpace: .sRGB)!.draw(in: tile, angle: -65)

    // Glossy top light.
    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Speed lines to the left of the stopwatch.
    color(0xFFFFFF, 0.55).setFill()
    for (i, w) in [0.10, 0.145, 0.075].enumerated() {
        let h = size * 0.032
        let y = rect.midY + size * (0.03 - Double(i) * 0.075)
        let line = NSRect(x: rect.minX + size * 0.06, y: y, width: size * w, height: h)
        NSBezierPath(roundedRect: line, xRadius: h / 2, yRadius: h / 2).fill()
    }

    // The stopwatch, drawn by hand (SF Symbols may not be used in app icons).
    // Same geometry as the menu bar icon in Sources/Pidstop/UI/MenuBarIcon.swift; keep the two in sync.
    NSGraphicsContext.saveGraphicsState()
    let glow = NSShadow()
    glow.shadowColor = color(0x8A1410, 0.45)
    glow.shadowBlurRadius = size * 0.03
    glow.shadowOffset = NSSize(width: 0, height: -size * 0.012)
    glow.set()
    // One transparency layer so the shadow falls from the whole watch, not from each part.
    let cg = NSGraphicsContext.current!.cgContext
    cg.beginTransparencyLayer(auxiliaryInfo: nil)
    drawStopwatch(center: NSPoint(x: rect.midX + size * 0.06, y: rect.midY - size * 0.025), size: size)
    cg.endTransparencyLayer()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

func drawStopwatch(center c: NSPoint, size: CGFloat) {
    let radius = size * 0.175   // centre line of the case ring
    let ring = size * 0.05
    let outer = radius + ring / 2

    // Draws a rounded bar that starts inside the ring and sticks out in direction `degrees` (0 = 12 o'clock).
    func knob(_ degrees: CGFloat, width: CGFloat, length: CGFloat) {
        let t = NSAffineTransform()
        t.translateX(by: c.x, yBy: c.y)
        t.rotate(byDegrees: -degrees)
        let bar = NSBezierPath(roundedRect: NSRect(x: -width / 2, y: outer - ring / 2, width: width,
                                                   height: length + ring / 2),
                               xRadius: width / 2, yRadius: width / 2)
        bar.transform(using: t as AffineTransform)
        bar.fill()
    }

    NSColor.white.setFill()
    NSColor.white.setStroke()

    // Crown: a stem with a wide cap on top.
    knob(0, width: size * 0.045, length: size * 0.05)
    let capH = size * 0.045
    let cap = NSRect(x: c.x - size * 0.07, y: c.y + outer + size * 0.035, width: size * 0.14, height: capH)
    NSBezierPath(roundedRect: cap, xRadius: capH / 2, yRadius: capH / 2).fill()
    // Lap pusher at half past one.
    knob(45, width: size * 0.04, length: size * 0.035)

    // Case.
    let body = NSBezierPath(ovalIn: NSRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2))
    body.lineWidth = ring
    body.stroke()

    // Elapsed time: a translucent wedge from 12 o'clock to the hand.
    let handAngle: CGFloat = 30   // math degrees: 2 o'clock
    let face = radius - ring / 2 - size * 0.022
    let wedge = NSBezierPath()
    wedge.move(to: c)
    wedge.appendArc(withCenter: c, radius: face, startAngle: 90, endAngle: handAngle, clockwise: true)
    wedge.close()
    NSColor.white.withAlphaComponent(0.4).setFill()
    wedge.fill()

    // Hand and hub.
    NSColor.white.setFill()
    let hand = NSBezierPath()
    hand.move(to: c)
    let rad = handAngle * .pi / 180
    hand.line(to: NSPoint(x: c.x + cos(rad) * face * 0.92, y: c.y + sin(rad) * face * 0.92))
    hand.lineWidth = size * 0.038
    hand.lineCapStyle = .round
    hand.stroke()
    let hub = size * 0.036
    NSBezierPath(ovalIn: NSRect(x: c.x - hub, y: c.y - hub, width: hub * 2, height: hub * 2)).fill()
}

for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        if let data = render(base * scale) {
            try? data.write(to: URL(fileURLWithPath: "\(out)/\(name)"))
        }
    }
}
if CommandLine.arguments.count > 2, let data = render(512) {
    try? data.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
}
