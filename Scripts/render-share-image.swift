// Renders the picture shared links to ThUNER's pages show (Open Graph, 1200×630): the icon and name, what it is,
// and its tools, on the website's dark header colour. Kept to what reads at the ~500 px LinkedIn and Messages show it.
// Usage: swift Scripts/render-share-image.swift [output.png]   (default docs/share.png)
import AppKit
let size = NSSize(width: 1200, height: 630)
func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha) }
let background = color(0x1F222B), deep = color(0x121317), ink = color(0xECEBE8), muted = color(0x9A9BA3), orange = color(0xFF7F22)
let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().path
let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "\(root)/docs/share.png"
func text(_ s: String, _ font: NSFont, _ c: NSColor, kern: CGFloat = 0) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: c, .kern: kern]) }
func draw() {
    NSGradient(starting: background, ending: deep)!.draw(in: NSRect(origin: .zero, size: size), angle: -35)
    NSImage(contentsOfFile: "\(root)/Resources/AppIcon.icns")?.draw(in: NSRect(x: 72, y: 482, width: 80, height: 80))
    let mark = NSMutableAttributedString()
    mark.append(text("T", .systemFont(ofSize: 64, weight: .heavy), orange, kern: 3))
    mark.append(text("h", .systemFont(ofSize: 64, weight: .regular), muted, kern: 3))
    mark.append(text("UNER", .systemFont(ofSize: 64, weight: .heavy), orange, kern: 3))
    mark.draw(at: NSPoint(x: 166, y: 486))
    text("A free and open source listening toolkit for your Mac", .systemFont(ofSize: 38, weight: .bold), ink)
        .draw(at: NSPoint(x: 76, y: 400))
    let tools: [(String, String)] = [
        ("Digital cover art", "Tuneshine or any browser"),
        ("Multi-scrobbler", "Last.fm, ListenBrainz, Koito, Maloja"),
        ("Listening history", "Every source, in one place"),
        ("Low-latency streaming", "Around your home network"),
        ("Built-in Shazam", "Records, radio, the room"),
        ("Automatable", "Scriptable, integration-ready"),
    ]
    for (i, tool) in tools.enumerated() {
        let x: CGFloat = i % 2 == 0 ? 76 : 628, y: CGFloat = 300 - CGFloat(i / 2) * 112
        orange.setFill(); NSBezierPath(roundedRect: NSRect(x: x, y: y - 34, width: 6, height: 76), xRadius: 3, yRadius: 3).fill()
        text(tool.0, .systemFont(ofSize: 34, weight: .bold), ink).draw(at: NSPoint(x: x + 24, y: y))
        text(tool.1, .systemFont(ofSize: 26, weight: .medium), muted).draw(at: NSPoint(x: x + 24, y: y - 36))
    }
}
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1200, pixelsHigh: 630, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                           isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = size
NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep); draw(); NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
print("Wrote \(output)")
