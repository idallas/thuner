import Foundation
import Synchronization

/// The SonoBus-style method. Each packet is written at its own place in time (its `sampleTime`), so packets that
/// arrive out of order just fill in. The read position trails the newest audio by a target delay that follows the
/// measured network jitter: quiet wired networks get a few milliseconds, Wi-Fi gets what it needs. Instead of
/// dropping samples, the read position advances at a rate a few hundred parts per million either side of 1,
/// steered by how far the buffer is from its target, which both follows the sender's clock and eases the buffer to
/// a new target without a jump. Audio that never arrives is faded out and back in.
public final class ResilientPlayout: Playout, @unchecked Sendable {
    public let method = StreamMethod.resilient
    /// The least extra buffer to keep beyond what the jitter calls for.
    public let minimumFrames: Int

    /// Frames held: 2.7 s at 48 kHz, so even at 192 kHz it's well over twice the largest buffer (0.25 s).
    private let capacity = 131_072
    private let buffer: UnsafeMutablePointer<Float>
    /// The sender frame each slot holds, so a slot from a lost packet (or a lap ago) reads as missing.
    private let stamps: UnsafeMutablePointer<Int64>

    private var streamID: UInt16?
    private var sampleRate = 48_000.0
    private var packetFrames = 128
    /// One past the newest frame received.
    private var newestEnd: Int64 = 0
    /// The stream's first sample time: every position here is an offset from it, so whatever a packet's 64-bit
    /// sample time says, the arithmetic stays small.
    private var origin: UInt64?
    /// Furthest a packet may sit from the newest audio, either way, and still be placed (2 buffer lengths).
    private var placeable: Int64 { Int64(capacity / 2) }
    /// Where playback is, in the sender's frames; nil until there's something to play.
    private var readPosition: Double?
    /// Output frames rendered since the last packet arrived.
    private var framesSincePacket = 0

    // Jitter: each packet's transit time (arrival minus its place in the stream) against the quickest recent one.
    private var blockStart = -Double.infinity
    private var currentMin = Double.infinity
    private var previousMin = Double.infinity
    private var peakLateness = 0.0
    private var peakAt = 0.0
    private var lastArrival = 0.0
    private var firstArrival: Double?

    // Steering.
    private var ratio = 1.0
    private var integral = 0.0
    private var fillAverage = 0.0
    private var renderFrames = 128
    private var ratioAverage = 0.0

    // Concealment: a gain that eases to 0 over missing audio and back, and the last real sample per channel.
    private var gain: Float = 0
    private var heldLeft: Float = 0
    private var heldRight: Float = 0
    private var wasMissing = false

    private var local = PlayoutStats()
    private let published = StatsBox()

    /// When lost packets are being asked for again: the round trip to the sender (a Double's bits; 0 = not
    /// resending). After a loss the buffer then also keeps room for one packet (a loss is only noticed when the next
    /// one arrives) plus that round trip, for 15 seconds, so resends arrive in time to be played.
    private let resendRoundTrip = Atomic<UInt64>(0)
    private var framesSinceLoss = Int.max / 2
    public func setResendRoundTrip(_ seconds: Double) { resendRoundTrip.store(seconds.bitPattern, ordering: .relaxed) }

    /// How fast the read rate may differ from 1, either way (0.5% is about 9 cents of pitch, only while catching up).
    private let maxSlew = 0.005
    private let kp = 2e-5
    private let ki = 2e-6

    /// The output's sample rate, when it differs from the stream's (0: the same). The read rate is then this ratio,
    /// steered as usual.
    public let outputRate: Double

    /// How the buffer comes back down after growing for a spike.
    public let adapt: BufferAdapt
    /// What it has learned about the network. Only this playout touches it while it plays; once it has stopped,
    /// hand it to the next playout of the same stream (`learned`).
    public let learned: JitterHistory

    /// `history`: what an earlier playout of the same stream learned (grow-only and adaptive carry on from it).
    public init(minimumFrames: Int, outputRate: Double = 0, adapt: BufferAdapt = .quick, history: JitterHistory? = nil) {
        self.minimumFrames = max(minimumFrames, 0)
        self.outputRate = outputRate
        self.adapt = adapt
        learned = adapt != .quick ? history ?? JitterHistory() : JitterHistory()
        peakLateness = switch adapt {
        case .quick: 0
        case .growOnly: learned.peak
        case .adaptive: learned.allowance
        }
        buffer = .allocate(capacity: capacity * 2)
        buffer.initialize(repeating: 0, count: capacity * 2)
        stamps = .allocate(capacity: capacity)
        stamps.initialize(repeating: .min, count: capacity)
        local.method = .resilient
    }

    deinit {
        buffer.deallocate()
        stamps.deallocate()
    }

    public var stats: PlayoutStats { published.current }


    /// What the buffer aims for: an output buffer (plus interpolation), the jitter, and the floor.
    var targetFrames: Double {
        let jitter = peakLateness * sampleRate * 1.3
        return min(Double(renderFrames + 2 + minimumFrames) + jitter + resendAllowance, sampleRate * 0.25)
    }

    private var resendAllowance: Double {
        let rtt = Double(bitPattern: resendRoundTrip.load(ordering: .relaxed))
        guard rtt > 0, Double(framesSinceLoss) < 15 * sampleRate else { return 0 }
        return Double(packetFrames) + (rtt + 0.001) * sampleRate
    }

    /// Where the sender is now, in its frames, if packets always took the quickest recent transit time. Measuring
    /// the buffer against this rather than against the newest packet keeps it steady: the newest packet jumps
    /// with every arrival and with jitter.
    private func senderPosition(at now: Double) -> Double {
        (now - min(previousMin, currentMin)) * sampleRate
    }

    public func receive(_ header: AudioPacketHeader, samples: UnsafePointer<Float>, arrival: Double) {
        if header.streamID != streamID {
            streamID = header.streamID
            sampleRate = Double(header.sampleRate)
            newestEnd = 0
            origin = nil
            readPosition = nil
            stamps.update(repeating: .min, count: capacity)
            blockStart = -.infinity
            currentMin = .infinity
            previousMin = .infinity
            // The sender stopping and starting (between sides) is the same network: the slower modes keep what they
            // learned.
            if adapt == .quick { peakLateness = 0 }
            firstArrival = nil
            local = PlayoutStats()
            local.method = .resilient
            local.sampleRate = sampleRate
        }
        packetFrames = header.frames
        if origin == nil { origin = header.sampleTime }
        let start = Int64(bitPattern: header.sampleTime &- origin!)
        // Nowhere near the stream (the gate in front should have caught it): ignore rather than jump.
        guard start >= 0, newestEnd == 0 || abs(start - newestEnd) <= placeable else { return }
        let end = start + Int64(header.frames)
        // A resend is a round trip late by design; counting it as jitter would grow the buffer for nothing.
        if !header.resent { trackJitter(transit: arrival - Double(start) / sampleRate, arrival: arrival) }
        if firstArrival == nil { firstArrival = arrival }
        framesSincePacket = 0
        local.received += 1

        if let position = readPosition {
            if Double(end) <= position {
                // A resent copy can come after the original already played: that's not audio missed.
                if !header.resent { local.late += 1 }
                return
            }
            if Double(start) > position + Double(capacity / 2) {
                // Far ahead of playback (we'd stalled, or the sender jumped): start again from here.
                readPosition = nil
            }
        }
        for i in 0..<header.frames {
            let frame = start + Int64(i)
            let slot = Int(frame % Int64(capacity))
            buffer[slot * 2] = samples[i * 2]
            buffer[slot * 2 + 1] = samples[i * 2 + 1]
            stamps[slot] = frame
        }
        newestEnd = max(newestEnd, end)
    }

    private func trackJitter(transit: Double, arrival: Double) {
        // The quickest transit over the last 2–4 seconds is the baseline; it moves slowly with clock drift.
        if arrival - blockStart > 2 {
            previousMin = currentMin
            currentMin = transit
            blockStart = arrival
        } else {
            currentMin = min(currentMin, transit)
        }
        // No more than the buffer could ever hold for it (one odd packet can't pin the buffer at its maximum).
        let lateness = min(max(0, transit - min(previousMin, currentMin)), 0.25)
        // Jump up to any new peak and hold it for 5 seconds (Wi-Fi hiccups tend to come back), then let it decay
        // with a 5 second half-life; grow-only keeps it.
        if lateness >= peakLateness {
            peakLateness = lateness
            peakAt = arrival
        }
        let elapsed = max(arrival - lastArrival, 0)
        switch adapt {
        case .quick:
            if lateness < peakLateness, arrival - peakAt > 5 {
                peakLateness = max(lateness, peakLateness * pow(0.5, elapsed / 5))
            }
        case .growOnly:
            break
        case .adaptive:
            learned.note(lateness, at: arrival)
            peakLateness = learned.allowance
        }
        if adapt != .adaptive { learned.peak = max(learned.peak, lateness) }
        lastArrival = arrival
    }

    public func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, now: Double) {
        defer { published.publish(local) }
        let nominal = outputRate > 0 ? sampleRate / outputRate : 1
        renderFrames = Int((Double(frames) * nominal).rounded(.up))
        framesSincePacket += renderFrames
        framesSinceLoss += renderFrames
        // A Wi-Fi stall can hold everything back for half a second and then deliver it at once; only well past that
        // has the stream stopped (the receiver closes the output after 2 s).
        guard streamID != nil, newestEnd > 0, Double(framesSincePacket) < sampleRate * 1 else {
            // Nothing coming in: stop, and line up afresh when audio returns.
            readPosition = nil
            firstArrival = nil
            fadeOutToSilence(left, right, frames: frames)
            local.playing = false
            return
        }
        // Listen to the network for a moment before starting, so the buffer starts out the right size.
        guard let firstArrival, now - firstArrival >= 0.2 else {
            fadeOutToSilence(left, right, frames: frames)
            local.playing = false
            return
        }
        let target = targetFrames
        let sender = senderPosition(at: now)
        if readPosition == nil {
            readPosition = sender - target
            fillAverage = target
            integral = 0
            ratio = 1
            wasMissing = true
        }
        var position = readPosition!
        let fill = sender - position
        fillAverage += (fill - fillAverage) * min(Double(frames) / (0.3 * sampleRate), 1)
        if abs(fill - target) > max(2 * target, sampleRate * 0.5) {
            // Hopelessly off: jump rather than slew. (Not after an ordinary stall: playback waits through it, and
            // the audio held back is worth playing late rather than throwing away.)
            position = sender - target
            fillAverage = target
            integral = 0
        }

        let error = fillAverage - target
        let dt = Double(renderFrames) / sampleRate
        // Integrate only near the target: while the buffer is still moving to a new target, the error says nothing
        // about the clocks, and integrating it would wind up and overshoot.
        if abs(error) < 48 { integral = max(-0.001 / ki, min(integral + error * dt, 0.001 / ki)) }
        ratio = 1 + max(-maxSlew, min(kp * error + ki * integral, maxSlew))

        for i in 0..<frames {
            let whole = position.rounded(.down)
            let t = Float(position - whole)
            let base = Int64(whole)
            var present = true
            var l0: Float = 0, l1: Float = 0, l2: Float = 0, l3: Float = 0
            var r0: Float = 0, r1: Float = 0, r2: Float = 0, r3: Float = 0
            sample(base - 1, &l0, &r0, &present)
            sample(base, &l1, &r1, &present)
            sample(base + 1, &l2, &r2, &present)
            sample(base + 2, &l3, &r3, &present)
            // Past the newest audio: the buffer ran dry (a stall). Behind it: a packet that never came.
            let dry = !present && base + 2 >= newestEnd
            if present {
                heldLeft = l1
                heldRight = r1
                gain = min(gain + 1 / 32, 1)
            } else {
                if !wasMissing {
                    if dry {
                        local.underruns += 1
                    } else {
                        local.lost += 1
                    }
                    framesSinceLoss = 0
                }
                gain = max(gain - 1 / 32, 0)
                local.missingFrames += 1
            }
            wasMissing = !present
            left[i] = gain * hermite(l0, l1, l2, l3, t)
            right[i] = gain * hermite(r0, r1, r2, r3, t)
            // Dry: wait here for the stalled audio rather than skip past it, so the stall costs only its own length
            // (and the buffer comes out of it bigger by that much, which the steering then eases back down).
            if !dry { position += ratio * nominal }
        }
        readPosition = position
        local.playing = true
        local.bufferedFrames = fillAverage
        local.targetFrames = target
        local.jitterFrames = peakLateness * sampleRate
        // Over time the buffer can't grow or shrink for good, so the average read rate is the clock difference.
        ratioAverage += (ratio - 1 - ratioAverage) * min(Double(frames) / (30 * sampleRate), 1)
        local.driftPPM = ratioAverage * 1_000_000
    }

    /// One frame of audio, or the held value if it's missing.
    @inline(__always)
    private func sample(_ frame: Int64, _ l: inout Float, _ r: inout Float, _ present: inout Bool) {
        if frame >= 0 {
            let slot = Int(frame % Int64(capacity))
            if stamps[slot] == frame {
                l = buffer[slot * 2]
                r = buffer[slot * 2 + 1]
                return
            }
        }
        l = heldLeft
        r = heldRight
        present = false
    }

    private func fadeOutToSilence(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, frames: Int) {
        wasMissing = true
        for i in 0..<frames {
            gain = max(gain - 1 / 32, 0)
            left[i] = gain * heldLeft
            right[i] = gain * heldRight
        }
    }
}

/// How the resilient buffer comes back down after a spike made it grow.
public enum BufferAdapt: String, CaseIterable, Sendable {
    // In the order the picker shows them.
    /// Hold for 5 s, then halve every 5 s: right for Ethernet, where jitter is steady. On Wi-Fi it shrinks just in
    /// time for the next spike (AWDL, 2026-12-16: 12 ms, a dropout, 77 ms, 12 ms…).
    case quick
    /// Cover the last 10 minutes' lateness bar the worst couple of seconds (`JitterHistory`): grows within seconds
    /// for a pattern that keeps coming back, writes off a freak stall as a glitch, and comes back down as bad
    /// seconds age out (AWDL off, Ethernet plugged in).
    case adaptive
    /// Never come down while listening (SonoBus's up-only auto): no repeat dropouts, but no recovery either.
    case growOnly

    /// The choice as the tradeoff it is (Settings → Streaming → Priority).
    public var name: String {
        switch self {
        case .quick: "Lower delay"
        case .adaptive: "Balanced"
        case .growOnly: "Fewer glitches"
        }
    }

    public var help: String {
        switch self {
        case .quick: "Shrinks the buffer a few seconds after each delay spike. Lowest delay; on Wi-Fi, more glitches."
        case .adaptive: "Covers the last 10 minutes' delays bar the worst couple of seconds, and shrinks as the network calms down."
        case .growOnly: "Grows the buffer for every delay spike and keeps it until you stop listening."
        }
    }
}

/// What the resilient buffer has learned about the network: the worst lateness in each second of audio over the
/// last 10 minutes of it (pauses don't count). The adaptive buffer covers all but the worst few of those seconds:
/// a glitch budget. One freak stall costs a glitch instead of pinning the buffer high for good; a pattern that
/// keeps coming back (AWDL's ~90 ms every half second) is covered within seconds; and once the network calms down
/// the bad seconds age out and the buffer comes back down. Updated on the render thread: no locks or allocation.
public final class JitterHistory: @unchecked Sendable {
    /// Seconds of audio remembered.
    public static let window = 600
    /// Seconds in the window the buffer needn't cover (about one glitch every 5 minutes).
    public let budget: Int
    /// The worst lateness seen at all (grow-only's size).
    public internal(set) var peak = 0.0
    /// What the adaptive buffer covers, in seconds of lateness.
    public private(set) var allowance = 0.0

    private let seconds: UnsafeMutablePointer<Double>
    private var count = 0
    private var next = 0
    private var bucketStart = -Double.infinity
    private var bucketMax = 0.0
    private let scratch: UnsafeMutablePointer<Double>

    public init(budget: Int = 2) {
        self.budget = max(budget, 0)
        seconds = .allocate(capacity: Self.window)
        seconds.initialize(repeating: 0, count: Self.window)
        scratch = .allocate(capacity: Self.window + 1)
        scratch.initialize(repeating: 0, count: Self.window + 1)
    }

    deinit {
        seconds.deallocate()
        scratch.deallocate()
    }

    func note(_ lateness: Double, at time: Double) {
        if time - bucketStart >= 1 {
            if bucketStart.isFinite {
                seconds[next] = bucketMax
                next = (next + 1) % Self.window
                count = min(count + 1, Self.window)
            }
            bucketStart = time
            bucketMax = 0
        }
        bucketMax = max(bucketMax, lateness)
        peak = max(peak, lateness)
        // A second worse than the allowance: rework it now (it may need to grow); otherwise once a second.
        if bucketMax > allowance || time == bucketStart { update() }
    }

    /// Covers every second but the worst `skip`, where skip grows with the window. A history under a minute old
    /// covers everything (a first stall a few seconds in); after that the single worst second is always written
    /// off, so one freak stall (the radio reconfiguring) doesn't hold the buffer up for ten minutes.
    private func update() {
        let skip = count < 60 || budget == 0 ? 0 : max(1, budget * count / Self.window)
        for i in 0..<count { scratch[i] = seconds[i] }
        var n = count
        scratch[n] = bucketMax
        n += 1
        // The (skip+1)-th largest: a partial selection, skip is tiny.
        var result = 0.0
        for k in 0...min(skip, n - 1) {
            var best = k
            for j in (k + 1)..<n where scratch[j] > scratch[best] { best = j }
            (scratch[k], scratch[best]) = (scratch[best], scratch[k])
            result = scratch[k]
        }
        allowance = result
    }
}
