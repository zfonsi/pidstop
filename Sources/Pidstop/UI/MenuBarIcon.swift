import AppKit
import SwiftUI

/// The hand-drawn stopwatch as a SwiftUI view (popover logo, "restarted by Pidstop" badge).
/// Tinted with `foregroundStyle` like an SF Symbol.
struct StopwatchMark: View {
    var height: CGFloat

    var body: some View {
        Image(nsImage: MenuBarIcon.make())
            .renderingMode(.template)
            .resizable()
            .aspectRatio(16.0 / 18.0, contentMode: .fit)
            .frame(height: height)
    }
}

/// The stopwatch in the menu bar, drawn by hand instead of using an SF Symbol so the
/// app's "logo" is entirely our own. Same geometry as the app icon (scripts/make-icon.swift),
/// keep the two in sync.
enum MenuBarIcon {
    static func make() -> NSImage {
        let image = NSImage(size: NSSize(width: 16, height: 18), flipped: false) { _ in
            drawStopwatch(center: NSPoint(x: 7.6, y: 7.4), unit: 32)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Pidstop"
        return image
    }

    /// `unit` is the edge length of the app icon this stopwatch would sit on; every measure is a fraction of it.
    static func drawStopwatch(center c: NSPoint, unit: CGFloat) {
        let radius = unit * 0.175   // centre line of the case ring
        let ring = unit * 0.05
        let outer = radius + ring / 2

        // A rounded bar that starts inside the ring and sticks out in direction `degrees` (0 = 12 o'clock).
        func knob(_ degrees: CGFloat, width: CGFloat, length: CGFloat) {
            var t = AffineTransform(translationByX: c.x, byY: c.y)
            t.rotate(byDegrees: -degrees)
            let bar = NSBezierPath(roundedRect: NSRect(x: -width / 2, y: outer - ring / 2, width: width,
                                                       height: length + ring / 2),
                                   xRadius: width / 2, yRadius: width / 2)
            bar.transform(using: t)
            bar.fill()
        }

        NSColor.black.setFill()
        NSColor.black.setStroke()

        // Crown: a stem with a wide cap on top, and the lap pusher at half past one.
        knob(0, width: unit * 0.045, length: unit * 0.05)
        let capH = unit * 0.045
        let cap = NSRect(x: c.x - unit * 0.07, y: c.y + outer + unit * 0.035, width: unit * 0.14, height: capH)
        NSBezierPath(roundedRect: cap, xRadius: capH / 2, yRadius: capH / 2).fill()
        knob(45, width: unit * 0.04, length: unit * 0.035)

        // Case.
        let body = NSBezierPath(ovalIn: NSRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2))
        body.lineWidth = ring
        body.stroke()

        // Elapsed time: a translucent wedge from 12 o'clock to the hand.
        let handAngle: CGFloat = 30   // math degrees: 2 o'clock
        let face = radius - ring / 2 - unit * 0.022
        let wedge = NSBezierPath()
        wedge.move(to: c)
        wedge.appendArc(withCenter: c, radius: face, startAngle: 90, endAngle: handAngle, clockwise: true)
        wedge.close()
        NSColor.black.withAlphaComponent(0.4).setFill()
        wedge.fill()

        // Hand and hub.
        NSColor.black.setFill()
        let hand = NSBezierPath()
        hand.move(to: c)
        let rad = handAngle * .pi / 180
        hand.line(to: NSPoint(x: c.x + cos(rad) * face * 0.92, y: c.y + sin(rad) * face * 0.92))
        hand.lineWidth = unit * 0.038
        hand.lineCapStyle = .round
        hand.stroke()
        let hub = unit * 0.036
        NSBezierPath(ovalIn: NSRect(x: c.x - hub, y: c.y - hub, width: hub * 2, height: hub * 2)).fill()
    }
}
