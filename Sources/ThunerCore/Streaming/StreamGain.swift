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

    /// Keeps the boost off the silence between records: the input's surface noise and hum, boosted with the
    /// music, sat above listeners' silence floor (a turntable's −64 dBFS noise read −52 at +12 dB). The boost
    /// fades in within a few milliseconds of the input reaching the silence threshold, stays through quiet
    /// passages for `hold`, then fades out. Capture thread only, one buffer at a time.
    public struct Gate: Sendable {
        /// Where the boost starts, as a sample's magnitude (the input's silence threshold; 0 boosts everything).
        public var threshold: Float = 0
        /// The multiplier at the end of the last buffer.
        public private(set) var current: Float = 1
        private var quietFrames = Int.max
        private let holdFrames: Int
        private let attackFrames: Float
        private let releaseFrames: Float

        public init(sampleRate: Double, hold: Double = 1.5, attack: Double = 0.005, release: Double = 0.4) {
            holdFrames = Int(hold * sampleRate)
            attackFrames = Float(max(attack * sampleRate, 1))
            releaseFrames = Float(max(release * sampleRate, 1))
        }

        /// The multiplier at the start and end of a buffer of `frames` whose loudest sample is `peak`, for a
        /// ramp across it. With `gain` 1 it's 1 throughout.
        public mutating func next(peak: Float, frames: Int, gain: Float) -> (start: Float, end: Float) {
            let start = current
            if threshold <= 0 || peak >= threshold { quietFrames = 0 } else if quietFrames < Int.max - frames { quietFrames += frames }
            let target: Float = quietFrames <= holdFrames ? gain : 1
            // Rates in multiplier per frame: the whole range (1 to `gain`) within the attack or release time.
            let range = max(abs(gain - 1), 0.0001)
            if target > current {
                current = min(target, current + range * Float(frames) / attackFrames)
            } else if target < current {
                current = max(target, current - range * Float(frames) / releaseFrames)
            }
            return (start, current)
        }
    }
}

