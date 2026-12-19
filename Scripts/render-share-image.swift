// Renders the picture shared links to ThUNER's pages show (Open Graph, 1200×630): the icon and wordmark, what it
// does in one line, and the panel (docs/panel.png) on the right, on the website's dark header colour.
// Usage: swift Scripts/render-share-image.swift [output.png]   (default docs/share.png)
import AppKit

let size = NSSize(width: 1200, height: 630)

func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}
// The thuner theme's dark colours.
let background = color(0x1F222B), backgroundDeep = color(0x121317), ink = color(0xECEBE8), muted = color(0x9A9BA3),
    orange = color(0xFF7F22), orangeSoft = color(0xFF9A4D)

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().path
let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "\(root)/docs/share.png"

func attributed(_ parts: [(String, NSFont, NSColor)], tracking: CGFloat = 0) -> NSAttributedString {
    let result = NSMutableAttributedString()
    for (string, font, color) in parts {
        result.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .kern: tracking]))
    }
    return result
}

func draw() {
    // A soft diagonal fade, and a warm glow behind the panel.
    NSGradient(starting: background, ending: backgroundDeep)!.draw(in: NSRect(origin: .zero, size: size), angle: -35)
    let glow = NSGradient(colors: [orange.withAlphaComponent(0.25), orange.withAlphaComponent(0)])!
    glow.draw(fromCenter: NSPoint(x: 900, y: 315), radius: 0, toCenter: NSPoint(x: 900, y: 315), radius: 420, options: [])

    // Kept to what reads at the size LinkedIn and Messages show it (~500 px wide), which print the page's title and
    // address under it anyway: the icon, the name, one line, and the top of the panel, large.
    NSImage(contentsOfFile: "\(root)/Resources/AppIcon.icns")?.draw(in: NSRect(x: 80, y: 330, width: 130, height: 130))
    attributed([("T", .systemFont(ofSize: 104, weight: .heavy), orange),
                ("h", .systemFont(ofSize: 104, weight: .regular), muted),
                ("UNER", .systemFont(ofSize: 104, weight: .heavy), orange)], tracking: 4)
        .draw(at: NSPoint(x: 228, y: 336))
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineHeightMultiple = 1.05
    NSAttributedString(string: "Knows what's playing, from records to Spotify.",
                       attributes: [.font: NSFont.systemFont(ofSize: 48, weight: .bold),
                                    .foregroundColor: ink, .paragraphStyle: paragraph])
        .draw(with: NSRect(x: 84, y: 150, width: 560, height: 150), options: [.usesLineFragmentOrigin])

    // The panel's header and now-playing card (the top of docs/panel.png), with a shadow.
    guard let panel = NSImage(contentsOfFile: "\(root)/docs/panel.png"),
          let cg = panel.cgImage(forProposedRect: nil, context: nil, hints: nil) else { fatalError("docs/panel.png missing") }
    // The screenshot has a transparent margin around the panel: crop to the panel itself, down to under the card.
    let crop = CGRect(x: Double(cg.width) * 0.062, y: Double(cg.height) * 0.034,
                      width: Double(cg.width) * 0.876, height: Double(cg.height) * 0.33).integral
    guard let top = cg.cropping(to: crop) else { return }
    let width: CGFloat = 480
    let height = width * crop.height / crop.width
    let rect = NSRect(x: 668, y: (size.height - height) / 2 - 10, width: width, height: height)
    let path = NSBezierPath(roundedRect: rect, xRadius: 20, yRadius: 20)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.6)
    shadow.shadowBlurRadius = 40
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.set()
    color(0xEDEDED).setFill(); path.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.saveGraphicsState()
    path.addClip()
    NSImage(cgImage: top, size: NSSize(width: width, height: height)).draw(in: rect)
    NSGraphicsContext.restoreGraphicsState()
}

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = size
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
draw()
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
print("Wrote \(output)")
