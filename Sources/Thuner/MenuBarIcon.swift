import AppKit

/// Menu bar template icons: a tuner gauge whose needle tells you the state. Resting at the left when idle,
/// swinging in while identifying, straight up ("in tune") when a track is confirmed. While playing it can also
/// work as a slow, stepped level meter, like a neon sign: the needle sits on a tick and the ticks up to it
/// are lit.
enum MenuBarIcon {
    enum Kind: Hashable {
        case idle, identifying, playing
        /// Playing, animated: the scale with no needle; `MenuBarMeterView` draws the needle and the lit ticks
        /// over it.
        case meter
        /// Another Mac (the turntable Mac) is listening: the gauge shows its state, with radio waves beside it.
        case elsewhere(playing: Bool)
        /// Listening is paused. Muted by hand: a crossed-out mic in place of the gauge (nothing to show on it
        /// anyway). An auto-pause (which wakes by itself when music starts): the gauge dimmed, with a "z".
        case paused(auto: Bool)
    }

    static let levels = 7
    /// The gauge's pivot, in the image's (unflipped) points.
    static let pivot = CGPoint(x: 10, y: 4)

    /// A tick of the scale, as a path from its inner to its outer end.
    static func tickPath(_ i: Int) -> (from: CGPoint, to: CGPoint, width: CGFloat) {
        let a = tickDegrees(i) * .pi / 180
        let inner: CGFloat = i == 3 ? 7.4 : 9.0
        return (CGPoint(x: pivot.x + cos(a) * inner, y: pivot.y + sin(a) * inner),
                CGPoint(x: pivot.x + cos(a) * 11.6, y: pivot.y + sin(a) * 11.6), i == 3 ? 1.8 : 1.4)
    }
    private static var cache: [Kind: NSImage] = [:]

    static func image(_ kind: Kind) -> NSImage {
        if let hit = cache[kind] { return hit }
        let image = draw(kind)
        cache[kind] = image
        return image
    }

    /// Angle of tick `i` (0 = rightmost at 40°, 6 = leftmost at 140°).
    static func tickDegrees(_ i: Int) -> CGFloat { 40 + CGFloat(i) * 50 / 3 }

    private static func draw(_ kind: Kind) -> NSImage {
        let isElsewhere: Bool
        var pausedAuto: Bool?
        let gaugeKind: Kind
        switch kind {
        case .elsewhere(let playing):
            isElsewhere = true
            gaugeKind = playing ? .playing : .identifying
        case .paused(let auto):
            isElsewhere = false
            pausedAuto = auto
            gaugeKind = .idle
        default:
            isElsewhere = false
            gaugeKind = kind
        }
        let wide = isElsewhere || pausedAuto == true
        let image = NSImage(size: NSSize(width: wide ? 27 : 20, height: 18), flipped: false) { _ in
            if pausedAuto == false {
                drawMutedMic(in: CGRect(x: 0, y: 0, width: 20, height: 18))
                return true
            }
            if pausedAuto != nil {
                // Dimmed: the gauge at half strength, drawn into a layer so its parts don't add up.
                NSGraphicsContext.current?.cgContext.setAlpha(0.45)
                NSGraphicsContext.current?.cgContext.beginTransparencyLayer(auxiliaryInfo: nil)
                drawGauge(gaugeKind)
                NSGraphicsContext.current?.cgContext.endTransparencyLayer()
                NSGraphicsContext.current?.cgContext.setAlpha(1)
            } else {
                drawGauge(gaugeKind)
            }
            if isElsewhere { drawWaves(around: CGPoint(x: 20.5, y: 9)) }
            if let auto = pausedAuto {
                if auto { drawSleep(at: CGPoint(x: 21, y: 3)) }
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = switch kind {
        case .idle: "ThUNER: idle"
        case .identifying: "ThUNER: identifying"
        case .playing, .meter: "ThUNER: playing"
        case .elsewhere: "ThUNER: another Mac is playing"
        case .paused(let auto): auto ? "ThUNER: paused until music plays" : "ThUNER: mic muted"
        }
        return image
    }

    /// A mic with a slash through it, the mute symbol (SF Symbols' mic.slash.fill, so it matches the panel's
    /// mute button), centred in `box` at about the gauge's height.
    private static func drawMutedMic(in box: CGRect) {
        guard let symbol = NSImage(systemSymbolName: "mic.slash.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium)) else { return }
        let size = symbol.size
        let scale = min(16 / size.width, 15 / size.height)
        let w = size.width * scale, h = size.height * scale
        let rect = CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
        symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
    }

    /// A small "z", for an auto-pause that wakes by itself.
    private static func drawSleep(at origin: CGPoint) {
        let z = NSBezierPath()
        z.move(to: CGPoint(x: origin.x, y: origin.y + 7))
        z.line(to: CGPoint(x: origin.x + 5, y: origin.y + 7))
        z.line(to: CGPoint(x: origin.x, y: origin.y))
        z.line(to: CGPoint(x: origin.x + 5, y: origin.y))
        z.lineWidth = 1.5
        z.lineCapStyle = .round
        z.lineJoinStyle = .round
        NSColor.black.set()
        z.stroke()
    }

    /// Two short arcs opening to the right, like a broadcast symbol.
    private static func drawWaves(around center: CGPoint) {
        NSColor.black.set()
        for (radius, alpha) in [(CGFloat(3.2), CGFloat(1)), (5.8, 0.7)] {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: -45, endAngle: 45)
            arc.lineWidth = 1.4
            arc.lineCapStyle = .round
            NSColor.black.withAlphaComponent(alpha).set()
            arc.stroke()
        }
    }

    private static func drawGauge(_ kind: Kind) {
        let pivot = Self.pivot

        // Scale: seven ticks across the top, the centre one longer.
        for i in 0..<levels {
            let a = tickDegrees(i) * .pi / 180
            let inner: CGFloat = i == 3 ? 7.4 : 9.0
            let tick = NSBezierPath()
            tick.move(to: CGPoint(x: pivot.x + cos(a) * inner, y: pivot.y + sin(a) * inner))
            tick.line(to: CGPoint(x: pivot.x + cos(a) * 11.6, y: pivot.y + sin(a) * 11.6))
            tick.lineWidth = i == 3 ? 1.8 : 1.4
            tick.lineCapStyle = .round
            let alpha: CGFloat = switch kind {
            case .idle: i == 3 ? 1 : 0.55
            case .meter: 0.3
            default: 1
            }
            NSColor.black.withAlphaComponent(alpha).set()
            tick.stroke()
        }
        NSColor.black.set()

        if kind == .meter {
            // The needle and lit ticks are layers on top (MenuBarMeterView); here only the hub.
            let r: CGFloat = 2.6
            NSBezierPath(ovalIn: CGRect(x: pivot.x - r, y: pivot.y - r, width: r * 2, height: r * 2)).fill()
            return
        }

        let needleDegrees: CGFloat = switch kind {
        case .idle: 148
        case .identifying: 118
        case .playing: 90
        case .meter: 90  // not drawn here
        case .elsewhere: 90  // drawn as .playing or .identifying
        case .paused: 148  // drawn as .idle
        }
        let a = needleDegrees * .pi / 180
        let needle = NSBezierPath()
        needle.move(to: pivot)
        let length: CGFloat = kind == .idle ? 8.5 : 10.5
        needle.line(to: CGPoint(x: pivot.x + cos(a) * length, y: pivot.y + sin(a) * length))
        needle.lineWidth = 1.8
        needle.lineCapStyle = .round
        needle.stroke()

        let r: CGFloat = kind == .idle || kind == .identifying ? 2.1 : 2.6
        let hub = NSBezierPath(ovalIn: CGRect(x: pivot.x - r, y: pivot.y - r, width: r * 2, height: r * 2))
        if kind == .idle {
            hub.lineWidth = 1.3
            hub.stroke()
        } else {
            hub.fill()
        }
    }
}

/// The moving parts of the menu bar meter, as Core Animation layers over the status item's button: the needle,
/// and the ticks from the needle leftwards lit (a rotating mask over a full-strength copy of the scale). The
/// window server animates them, so the needle glides with no work on ThUNER's main thread, and AppKit doesn't
/// redraw the button or its copies on other displays' menu bars (those show the scale without a needle).
/// The colour follows the menu bar's appearance, since layers don't get a template image's tinting.
final class MenuBarMeterView: NSView {
    private let needle = CAShapeLayer()
    private let lit = CALayer()
    private let litMask = CAShapeLayer()
    private let ticks = [CAShapeLayer(), CAShapeLayer()]  // the long centre tick, and the rest
    private var angle: CGFloat = .pi / 2

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        guard let root = layer else { return }
        let size = CGSize(width: 20, height: 18)
        let pivot = MenuBarIcon.pivot
        let anchor = CGPoint(x: pivot.x / size.width, y: pivot.y / size.height)

        let centre = CGMutablePath(), rest = CGMutablePath()
        for i in 0..<MenuBarIcon.levels {
            let t = MenuBarIcon.tickPath(i)
            let path = i == 3 ? centre : rest
            path.move(to: t.from)
            path.addLine(to: t.to)
        }
        for (layer, path, width) in [(ticks[0], centre, 1.8), (ticks[1], rest, 1.4)] as [(CAShapeLayer, CGPath, CGFloat)] {
            layer.frame = CGRect(origin: .zero, size: size)
            layer.path = path
            layer.lineWidth = width
            layer.lineCap = .round
            layer.fillColor = nil
            lit.addSublayer(layer)
        }
        lit.frame = CGRect(origin: .zero, size: size)
        // The half of the plane at or left of the needle (anticlockwise from it), turned with it; a few degrees
        // short of the needle so the tick it points at is fully lit.
        litMask.anchorPoint = anchor
        litMask.frame = CGRect(origin: .zero, size: size)
        let reach: CGFloat = 40
        litMask.path = CGPath(rect: CGRect(x: pivot.x - reach, y: pivot.y, width: reach * 2, height: reach), transform: nil)
        lit.mask = litMask
        root.addSublayer(lit)

        needle.anchorPoint = anchor
        needle.frame = CGRect(origin: .zero, size: size)
        let path = CGMutablePath()
        path.move(to: pivot)
        path.addLine(to: CGPoint(x: pivot.x + 10.5, y: pivot.y))
        needle.path = path
        needle.lineWidth = 1.8
        needle.lineCap = .round
        root.addSublayer(needle)

        // No implicit animations: point() animates explicitly.
        for layer in [needle, lit, litMask] + ticks { layer.actions = ["transform": NSNull(), "position": NSNull(), "bounds": NSNull()] }
        applyAngle(angle)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        var color = NSColor.black.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            color = (dark ? NSColor.white : NSColor.black).cgColor
        }
        needle.strokeColor = color
        for tick in ticks { tick.strokeColor = color }
    }

    private func applyAngle(_ a: CGFloat) {
        needle.transform = CATransform3DMakeRotation(a, 0, 0, 1)
        litMask.transform = CATransform3DMakeRotation(a - 7 * .pi / 180, 0, 0, 1)
    }

    /// Glides the needle to `fraction` (0 = left, 1 = right) over `duration`.
    func point(at fraction: Double, over duration: TimeInterval) {
        let degrees = 140 - 100 * min(max(fraction, 0), 1)
        let target = CGFloat(degrees) * .pi / 180
        let from = (needle.presentation()?.value(forKeyPath: "transform.rotation.z") as? CGFloat) ?? angle
        angle = target
        applyAngle(target)
        guard duration > 0 else { return }
        for (layer, offset) in [(needle as CALayer, CGFloat(0)), (litMask, -7 * .pi / 180)] {
            let animation = CABasicAnimation(keyPath: "transform.rotation.z")
            animation.fromValue = from + offset
            animation.toValue = target + offset
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(animation, forKey: "point")
        }
    }
}
