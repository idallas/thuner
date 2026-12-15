// Renders the disk image's window background (Resources/dmg-background.png and @2x) in the website's colours:
// the name, ThUNER's icon on the left with an arrow to Applications, and a line on what happens next.
// Icon positions match Scripts/dmg-settings.py.
// Usage: swift Scripts/render-dmg-background.swift
import AppKit

let size = NSSize(width: 600, height: 400)

func color(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}
// The website's light theme (style.css). A Finder window's background doesn't follow dark mode, so light it is.
let background = color(0xF6F4F1), line = color(0xE3E0DB), ink = color(0x1C1D21), muted = color(0x64666D),
    accent = color(0xFF7F22), accentInk = color(0xC85A08)

func text(_ string: String, at point: NSPoint, font: NSFont, color: NSColor, tracking: CGFloat = 0, centered: Bool = false) {
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: tracking]
    let width = (string as NSString).size(withAttributes: attributes).width
    let origin = centered ? NSPoint(x: point.x - width / 2, y: point.y) : point
    (string as NSString).draw(at: origin, withAttributes: attributes)
}

func draw() {
    background.setFill()
    NSRect(origin: .zero, size: size).fill()

    // The name, as the website's header has it, with a rule under it.
    text("ThUNER", at: NSPoint(x: 36, y: 20), font: .systemFont(ofSize: 24, weight: .heavy), color: accentInk, tracking: 0.5)
    line.setStroke()
    let rule = NSBezierPath(); rule.move(to: NSPoint(x: 36, y: 62)); rule.line(to: NSPoint(x: size.width - 36, y: 62))
    rule.lineWidth = 1; rule.stroke()

    // App → Applications: an arrow between the icons (centred at y 160, x 150 and 450).
    let y: CGFloat = 160
    accent.setStroke()
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 236, y: y)); arrow.line(to: NSPoint(x: 352, y: y))
    arrow.lineWidth = 3
    arrow.lineCapStyle = .round
    arrow.stroke()
    accent.setFill()
    let head = NSBezierPath()
    head.move(to: NSPoint(x: 368, y: y)); head.line(to: NSPoint(x: 350, y: y - 10)); head.line(to: NSPoint(x: 350, y: y + 10))
    head.close(); head.fill()
    text("Drag to Applications", at: NSPoint(x: 300, y: y - 34), font: .systemFont(ofSize: 13, weight: .semibold),
         color: ink, centered: true)

    // What happens next, so nobody runs it from the disk image or Downloads. (Above y 340: Finder's status bar
    // covers the bottom of the window, even with show_status_bar off.)
    text("Then open ThUNER from your Applications folder.", at: NSPoint(x: size.width / 2, y: 266),
         font: .systemFont(ofSize: 13), color: muted, centered: true)
    text("It lives in the menu bar and keeps itself up to date.", at: NSPoint(x: size.width / 2, y: 285),
         font: .systemFont(ofSize: 13), color: muted, centered: true)
}

func render(scale: CGFloat, to path: String) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    // Top-left origin, like Finder's icon positions.
    context.cgContext.translateBy(x: 0, y: size.height)
    context.cgContext.scaleBy(x: 1, y: -1)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().path
render(scale: 1, to: "\(root)/Resources/dmg-background.png")
render(scale: 2, to: "\(root)/Resources/dmg-background@2x.png")
print("Wrote Resources/dmg-background.png and @2x")
