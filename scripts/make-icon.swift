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

    // The stopwatch.
    let config = NSImage.SymbolConfiguration(pointSize: size * 0.38, weight: .bold)
        .applying(.init(paletteColors: [.white]))
    if let symbol = NSImage(systemSymbolName: "stopwatch", accessibilityDescription: nil)?
        .withSymbolConfiguration(config) {
        NSGraphicsContext.saveGraphicsState()
        let glow = NSShadow()
        glow.shadowColor = color(0x8A1410, 0.45)
        glow.shadowBlurRadius = size * 0.03
        glow.shadowOffset = NSSize(width: 0, height: -size * 0.012)
        glow.set()
        let s = symbol.size
        symbol.draw(in: NSRect(x: rect.midX - s.width / 2 + size * 0.06, y: rect.midY - s.height / 2,
                               width: s.width, height: s.height))
        NSGraphicsContext.restoreGraphicsState()
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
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
