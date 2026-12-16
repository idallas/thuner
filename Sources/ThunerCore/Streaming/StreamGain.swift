import Foundation

/// The sender's stream gain: a boost for a quiet input (a turntable at line level comes in 10–12 dB below
/// mastered music) with a soft limiter just under full scale, so a loud record or a click doesn't clip.
///
/// The limiter has no look-ahead, so it adds no delay: below `knee` a sample is only multiplied; above it, it
/// bends smoothly toward 1 and never passes it.
public enum StreamGain {
    /// The most boost offered, in dB.
    public static let maxDB = 18.0
    /// Where the limiter starts bending: −1 dBFS.
    public static let knee: Float = 0.891

    /// The multiplier for a gain in dB (clamped to 0…`maxDB`).
    public static func linear(dB: Double) -> Float {
        Float(pow(10, min(max(dB, 0), maxDB) / 20))
    }

    /// One sample, boosted and limited. Real-time safe.
    @inline(__always)
    public static func apply(_ sample: Float, gain: Float) -> Float {
        let x = sample * gain
        let magnitude = abs(x)
        guard magnitude > knee else { return x }
        let room = 1 - knee
        let bent = knee + room * tanh((magnitude - knee) / room)
        return x < 0 ? -bent : bent
    }

    /// A peak meter's reading after the gain: the boost added, and a peak past full scale shown at it.
    public static func meterDB(_ peakDB: Double, gainDB: Double) -> Double {
        guard gainDB > 0, peakDB > -160 else { return peakDB }
        return min(peakDB + min(gainDB, maxDB), 0)
    }
}
