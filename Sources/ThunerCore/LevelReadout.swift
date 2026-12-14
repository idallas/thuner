import Foundation

/// The text shown for a level meter ("−42 dB", "−∞"), steadied for reading. A level hovering at the bottom of the
/// scale (a stream carrying only its input's noise, around −60) used to flip between a number and "−∞" every
/// few ticks, and every flip went out to Twist Commando over Applug. So:
/// - the bottom has hysteresis: from "−∞", a number shows only above `floor + margin`; from a number, "−∞" only
///   below `floor - margin`;
/// - the text changes at most every `minInterval` (a number changing 20 times a second can't be read anyway).
/// The meter's value isn't held back; only its text.
public struct LevelReadout: Sendable {
    public static let silent = "−∞"

    public let floor: Double
    public let margin: Double
    public let minInterval: TimeInterval
    public private(set) var text: String
    private var isSilent = true
    private var lastChange: Date?

    public init(floor: Double = -60, margin: Double = 2, minInterval: TimeInterval = 0.2) {
        self.floor = floor
        self.margin = margin
        self.minInterval = minInterval
        text = Self.silent
    }

    /// The text to show for `db` now.
    @discardableResult
    public mutating func update(_ db: Double, at now: Date) -> String {
        isSilent = isSilent ? db <= floor + margin : db < floor - margin
        let next = isSilent ? Self.silent : Self.format(max(db, floor))
        if next != text, lastChange.map({ now.timeIntervalSince($0) >= minInterval }) ?? true {
            text = next
            lastChange = now
        }
        return text
    }

    /// "−42 dB", with a real minus sign.
    public static func format(_ db: Double) -> String {
        let n = Int(db.rounded())
        return n < 0 ? "−\(-n) dB" : "\(n) dB"
    }
}
