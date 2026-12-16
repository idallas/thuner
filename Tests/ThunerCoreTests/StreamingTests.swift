import Foundation
import Testing
@testable import ThunerCore

@Suite struct StreamWireTests {
    @Test func audioPacketRoundTrips() {
        let frames = 128
        var samples = [Float](repeating: 0, count: frames * 2)
        for i in 0..<samples.count { samples[i] = sin(Float(i) * 0.05) * 0.9 }
        samples[0] = 1.5  // clamps
        samples[1] = -1
        let header = AudioPacketHeader(streamID: 77, sequence: 4_000_000_000, sampleTime: 1 << 40, sampleRate: 48_000, frames: frames)
        var datagram = [UInt8](repeating: 0, count: StreamWire.maxDatagram)
        let size = datagram.withUnsafeMutableBytes { StreamWire.writeAudio(header, samples: samples, to: $0.baseAddress!) }
        #expect(size == StreamWire.headerSize + frames * 2 * 3)

        var decoded = [Float](repeating: 0, count: frames * 2)
        datagram.withUnsafeBytes { raw in
            let bytes = UnsafeRawBufferPointer(rebasing: raw[0..<size])
            #expect(StreamWire.kind(of: bytes) == .audio)
            let parsed = StreamWire.audioHeader(bytes)
            #expect(parsed == header)
            StreamWire.readSamples(bytes, header: header, into: &decoded)
        }
        #expect(abs(decoded[0] - 1) < 1e-6)
        #expect(abs(decoded[1] + 1) < 1e-6)
        for i in 2..<samples.count { #expect(abs(decoded[i] - samples[i]) < 1.0 / 8_000_000) }
    }

    @Test func rejectsTruncatedAndForeignPackets() {
        let samples = [Float](repeating: 0.1, count: 256)
        var datagram = [UInt8](repeating: 0, count: StreamWire.maxDatagram)
        let size = datagram.withUnsafeMutableBytes {
            StreamWire.writeAudio(AudioPacketHeader(streamID: 1, sequence: 0, sampleTime: 0, sampleRate: 48_000, frames: 128),
                                  samples: samples, to: $0.baseAddress!)
        }
        datagram.withUnsafeBytes { raw in
            #expect(StreamWire.audioHeader(UnsafeRawBufferPointer(rebasing: raw[0..<(size - 1)])) == nil)
            #expect(StreamWire.kind(of: UnsafeRawBufferPointer(rebasing: raw[1..<size])) == nil)
        }
    }

    @Test func controlMessagesRoundTrip() {
        let data = StreamWire.control(.subscribe, StreamWire.Subscribe(host: "studio-mac", method: .resilient))
        data.withUnsafeBytes { bytes in
            #expect(StreamWire.kind(of: bytes) == .subscribe)
            #expect(StreamWire.controlBody(StreamWire.Subscribe.self, from: bytes) == .init(host: "studio-mac", method: .resilient))
        }
    }

    @Test func ringKeepsOrderAndRefusesWhenFull() {
        let ring = SPSCRing(slotSize: 8, capacity: 4)
        for i in 0..<4 { #expect(ring.push { $0.storeBytes(of: UInt8(i), as: UInt8.self); return 1 }) }
        #expect(!ring.push { _ in 1 })
        var seen: [UInt8] = []
        while ring.pop({ seen.append($0[0]) }) {}
        #expect(seen == [0, 1, 2, 3])
    }

    @Test func packetizerSplitsArbitraryBuffers() {
        let packetizer = Packetizer(framesPerPacket: 128, sampleRate: 48_000, streamID: 9)
        let left = [Float](repeating: 0.25, count: 500)
        let right = [Float](repeating: -0.25, count: 500)
        var finished = 0
        finished += packetizer.append(left: left, right: right, frames: 100)
        finished += packetizer.append(left: left, right: right, frames: 300)
        #expect(finished == 3)
        var times: [UInt64] = []
        while packetizer.packets.pop({ times.append(StreamWire.audioHeader($0)!.sampleTime) }) {}
        #expect(times == [0, 128, 256])
    }
}

/// Two Macs in simulation: a sender ticking on its clock, a network that delays, jitters, reorders and loses
/// packets, and an output ticking on the receiver's clock.
struct StreamSimulation {
    var senderRate = 48_000.0
    /// The output device's rate (nil: the same as the sender's).
    var outputRate: Double?
    /// Sender clock error in parts per million (positive: it runs fast).
    var driftPPM = 0.0
    var packetFrames = 128
    var renderFrames = 128
    /// The output's buffer size changing partway (as it does when a smaller one is asked for after starting).
    var renderFramesChange: (at: Double, frames: Int)?
    var latency = 0.0005
    /// Extra random delay per packet, up to this many seconds.
    var jitter = 0.0
    var lossRate = 0.0
    /// Occasional big delay spikes (Wi-Fi): probability per packet, and size.
    var spikeRate = 0.0
    var spike = 0.0
    /// Spikes stop after this many seconds (the network calming down); nil: they never do.
    var spikesUntil: Double?
    /// Ask for lost packets again (as the receiver does for resilient), with this round trip; nil: don't.
    var resendRoundTrip: Double?
    var seconds = 60.0

    struct Result {
        var stats: PlayoutStats
        /// Output, left channel, for checking the signal came through intact.
        var output: [Float]
        var input: [Float]
    }

    func run(_ playout: Playout, seed: UInt64 = 1, keepAudio: Bool = false) -> Result {
        var rng = SplitMix(seed: seed)
        let senderPeriod = Double(packetFrames) / (senderRate * (1 + driftPPM / 1_000_000))
        var renderFrames = self.renderFrames
        var renderPeriod = Double(renderFrames) / (outputRate ?? senderRate)
        var nextSend = 0.0
        var nextRender = 0.0
        var sequence: UInt32 = 0
        var inFlight: [(arrival: Double, header: AudioPacketHeader, samples: [Float])] = []
        var sent: [UInt32: (header: AudioPacketHeader, samples: [Float])] = [:]
        var tracker = ResendTracker()
        let most = max(renderFrames, renderFramesChange?.frames ?? 0)
        var left = [Float](repeating: 0, count: most)
        var right = [Float](repeating: 0, count: most)
        var output: [Float] = []
        var input: [Float] = []
        var phase = 0.0

        while nextRender < seconds {
            if nextSend <= nextRender {
                var samples = [Float](repeating: 0, count: packetFrames * 2)
                for i in 0..<packetFrames {
                    // A 440 Hz tone at the sender's notion of time.
                    let v = Float(sin(phase) * 0.5)
                    phase += 2 * .pi * 440 / senderRate
                    samples[i * 2] = v
                    samples[i * 2 + 1] = -v
                    if keepAudio { input.append(v) }
                }
                let header = AudioPacketHeader(streamID: 1, sequence: sequence, sampleTime: UInt64(sequence) * UInt64(packetFrames),
                                               sampleRate: UInt32(senderRate), frames: packetFrames)
                sequence += 1
                if resendRoundTrip != nil { sent[header.sequence] = (header, samples) }
                if rng.unit() >= lossRate {
                    var delay = latency + rng.unit() * jitter
                    if rng.unit() < spikeRate, nextSend < spikesUntil ?? .infinity { delay += spike }
                    inFlight.append((nextSend + delay, header, samples))
                }
                nextSend += senderPeriod
            } else {
                // Deliver everything that has arrived by now, in arrival order.
                inFlight.sort { $0.arrival < $1.arrival }
                while let first = inFlight.first, first.arrival <= nextRender {
                    first.samples.withUnsafeBufferPointer { playout.receive(first.header, samples: $0.baseAddress!, arrival: first.arrival) }
                    inFlight.removeFirst()
                    if let rtt = resendRoundTrip {
                        let asked = tracker.received(first.header.sequence, resent: first.header.resent, at: first.arrival)
                            + tracker.due(at: first.arrival)
                        for s in asked {
                            // The resend can be lost too.
                            guard var copy = sent[s], rng.unit() >= lossRate else { continue }
                            copy.header.resent = true
                            inFlight.append((first.arrival + rtt, copy.header, copy.samples))
                        }
                        inFlight.sort { $0.arrival < $1.arrival }
                    }
                }
                if let change = renderFramesChange, nextRender >= change.at, renderFrames != change.frames {
                    renderFrames = change.frames
                    renderPeriod = Double(renderFrames) / (outputRate ?? senderRate)
                }
                playout.render(left: &left, right: &right, frames: renderFrames, now: nextRender)
                if keepAudio { output.append(contentsOf: left[0..<renderFrames]) }
                nextRender += renderPeriod
            }
        }
        return Result(stats: playout.stats, output: output, input: input)
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}

@Suite struct RawPlayoutTests {
    @Test func cleanNetworkPlaysBitExactWithNoAdjustments() {
        let result = StreamSimulation(seconds: 5).run(RawPlayout(targetFrames: 64), keepAudio: true)
        #expect(result.stats.underruns == 0)
        #expect(result.stats.adjustments == 0)
        // Playback starts partway into the tone: find where, then compare sample for sample (24-bit
        // quantization aside).
        let start = result.output.firstIndex { $0 != 0 }!
        // (Plain loops: CI's compiler gave up type-checking this as one expression.)
        func mismatch(at shift: Int, over count: Int) -> Float {
            var total: Float = 0
            for i in 0..<count { total += abs(result.output[start + i] - result.input[shift + i]) }
            return total
        }
        var offset = 0
        for shift in 1..<1_000 where mismatch(at: shift, over: 64) < mismatch(at: offset, over: 64) { offset = shift }
        var worst: Float = 0
        for i in 0..<10_000 { worst = max(worst, abs(result.output[start + i] - result.input[offset + i])) }
        #expect(worst < 1e-6)
    }

    @Test(arguments: [-80.0, -20.0, 20.0, 80.0])
    func followsClockDriftWithoutUnderruns(ppm: Double) {
        let result = StreamSimulation(driftPPM: ppm, seconds: 120).run(RawPlayout(targetFrames: 64))
        #expect(result.stats.underruns == 0)
        #expect(abs(result.stats.driftPPM - ppm) < 15, "measured \(result.stats.driftPPM) ppm")
        #expect(abs(result.stats.bufferedFrames - result.stats.targetFrames) < 20)
    }

    /// Two interfaces' clocks can be ~100 ppm apart (echo's M4 and trithena's Apollo were 92 on 2026-10-30), and a
    /// frame is shorter at higher rates, so the frames a second to correct grow with both.
    @Test(arguments: [(48_000.0, nil), (48_000.0, 44_100.0), (96_000.0, nil)] as [(Double, Double?)],
          [-200.0, -95.0, 95.0, 200.0])
    func followsLargeClockDriftAtAnyRate(rates: (Double, Double?), ppm: Double) {
        let (rate, output) = rates
        let sim = StreamSimulation(senderRate: rate, outputRate: output, driftPPM: ppm, seconds: 300)
        let result = sim.run(RawPlayout(targetFrames: Int(rate * 0.003), outputRate: output ?? 0))
        #expect(result.stats.underruns == 0)
        #expect(abs(result.stats.bufferedFrames - result.stats.targetFrames) < 20, "\(result.stats)")
        #expect(abs(result.stats.driftPPM - ppm) < 10, "measured \(result.stats.driftPPM) ppm")
    }

    @Test func ridesJitterShorterThanAPacket() {
        // 2 ms: less than a packet, so nothing arrives out of order.
        let result = StreamSimulation(driftPPM: 30, jitter: 0.002, seconds: 30).run(RawPlayout(targetFrames: 128))
        #expect(result.stats.underruns == 0)
        #expect(result.stats.late == 0)
    }

    @Test func catchesUpWhenTheOutputBufferShrinks() {
        let sim = StreamSimulation(renderFrames: 512, renderFramesChange: (at: 1, frames: 128), seconds: 5)
        let result = sim.run(RawPlayout(targetFrames: 64))
        #expect(result.stats.underruns == 0)
        #expect(abs(result.stats.bufferedFrames - result.stats.targetFrames) < 20, "\(result.stats)")
    }

    @Test func playsToAnOutputAtAnotherRate() {
        let result = StreamSimulation(outputRate: 44_100, driftPPM: 30, seconds: 60)
            .run(RawPlayout(targetFrames: 64, outputRate: 44_100), keepAudio: true)
        #expect(result.stats.underruns == 0)
        #expect(abs(result.stats.driftPPM - 30) < 15, "measured \(result.stats.driftPPM) ppm")
        // 48 kHz worth of tone in, 44.1 kHz out: the output holds 44.1/48 as many samples of it.
        #expect(abs(Double(result.output.count) / Double(result.input.count) - 44_100.0 / 48_000) < 0.01)
    }

    @Test func dropsPacketsThatArriveOutOfOrder() {
        // Jitter longer than a packet reorders them; a FIFO can only throw the stragglers away.
        let result = StreamSimulation(jitter: 0.006, seconds: 10).run(RawPlayout(targetFrames: 512))
        #expect(result.stats.late > 100)
    }

    @Test func countsLostPackets() {
        let result = StreamSimulation(lossRate: 0.01, seconds: 20).run(RawPlayout(targetFrames: 64))
        #expect(result.stats.lost > 30)
        // With less buffer than a packet, a missing packet leaves nothing to play: raw starts over.
        #expect(result.stats.underruns <= result.stats.lost)
        #expect(result.stats.playing)
    }
}

@Suite struct ResilientPlayoutTests {
    @Test func cleanNetworkSettlesNearTheMinimum() {
        let result = StreamSimulation(seconds: 20).run(ResilientPlayout(minimumFrames: 32))
        #expect(result.stats.underruns == 0)
        #expect(result.stats.lost == 0)
        // Output buffer + half a packet + minimum, in ms: about 5 ms.
        #expect(result.stats.targetMs < 6)
        #expect(abs(result.stats.bufferedFrames - result.stats.targetFrames) < 20)
    }

    @Test(arguments: [-100.0, -20.0, 20.0, 100.0])
    func followsClockDrift(ppm: Double) {
        let result = StreamSimulation(driftPPM: ppm, seconds: 120).run(ResilientPlayout(minimumFrames: 32))
        #expect(result.stats.underruns == 0)
        #expect(abs(result.stats.driftPPM - ppm) < 10, "measured \(result.stats.driftPPM) ppm")
        #expect(abs(result.stats.bufferedFrames - result.stats.targetFrames) < 20)
    }

    @Test(arguments: [44_100.0, 96_000.0])
    func playsToAnOutputAtAnotherRate(rate: Double) {
        let result = StreamSimulation(outputRate: rate, driftPPM: -40, jitter: 0.001, seconds: 60)
            .run(ResilientPlayout(minimumFrames: 32, outputRate: rate))
        #expect(result.stats.underruns == 0)
        #expect(result.stats.lost == 0)
        #expect(abs(result.stats.driftPPM + 40) < 10, "measured \(result.stats.driftPPM) ppm")
    }

    @Test func growsTheBufferForJitterAndReordering() {
        // Up to 8 ms of jitter reorders packets constantly at 2.7 ms each.
        let result = StreamSimulation(driftPPM: 40, jitter: 0.008, seconds: 60).run(ResilientPlayout(minimumFrames: 32))
        #expect(result.stats.targetMs > 8)
        #expect(result.stats.targetMs < 20)
        #expect(result.stats.underruns + result.stats.lost < 5, "\(result.stats)")
    }

    @Test func ridesOutWiFiSpikes() {
        let wifi = StreamSimulation(driftPPM: -30, jitter: 0.003, spikeRate: 0.002, spike: 0.03, seconds: 60)
        let result = wifi.run(ResilientPlayout(minimumFrames: 32))
        #expect(result.stats.targetMs < 60)
        // The first spike or two get through before the buffer has grown for them.
        #expect(result.stats.underruns + result.stats.lost < 10, "\(result.stats)")
    }

    @Test func growOnlyKeepsRoomForSpikesThatComeBack() {
        // Quiet Wi-Fi with a 60 ms spike about once a minute (AWDL on echo, 2026-12-16): shrinking between them
        // costs a dropout each time; grow-only pays for the first and then keeps the room.
        let wifi = StreamSimulation(driftPPM: -30, jitter: 0.003, spikeRate: 0.00005, spike: 0.06, seconds: 600)
        let shrinking = wifi.run(ResilientPlayout(minimumFrames: 32))
        let growing = wifi.run(ResilientPlayout(minimumFrames: 32, adapt: .growOnly))
        #expect(shrinking.stats.targetMs < 30, "\(shrinking.stats)")
        #expect(growing.stats.targetMs > 60, "\(growing.stats)")
        // Packets too late to play are faded over and counted as late.
        #expect(shrinking.stats.late >= 6, "\(shrinking.stats)")
        #expect(growing.stats.late <= 2, "\(growing.stats)")
    }

    @Test func adaptiveKeepsRoomWhileSpikesComeBack() {
        let wifi = StreamSimulation(driftPPM: -30, jitter: 0.003, spikeRate: 0.00005, spike: 0.06, seconds: 600)
        let shrinking = wifi.run(ResilientPlayout(minimumFrames: 32))
        let adaptive = wifi.run(ResilientPlayout(minimumFrames: 32, adapt: .adaptive))
        #expect(adaptive.stats.targetMs > 60, "\(adaptive.stats)")
        #expect(adaptive.stats.late <= shrinking.stats.late / 2, "\(adaptive.stats) vs \(shrinking.stats)")
    }

    @Test func adaptiveComesBackDownOnceItsCalm() {
        // Spikes for five minutes, then none (AWDL switched off, or Ethernet plugged in).
        let calming = StreamSimulation(driftPPM: -30, jitter: 0.003, spikeRate: 0.00005, spike: 0.06, spikesUntil: 300, seconds: 1200)
        let adaptive = calming.run(ResilientPlayout(minimumFrames: 32, adapt: .adaptive))
        let growOnly = calming.run(ResilientPlayout(minimumFrames: 32, adapt: .growOnly))
        #expect(adaptive.stats.targetMs < 15, "\(adaptive.stats)")
        #expect(growOnly.stats.targetMs > 60, "\(growOnly.stats)")
    }

    @Test func adaptiveForgetsStallsAfterTenMinutes() {
        // A few 200 ms stalls in the first minute, then 3 ms jitter: grow-only stays sized for the stalls;
        // adaptive lets them age out.
        let wifi = StreamSimulation(jitter: 0.003, spikeRate: 0.000_2, spike: 0.2, spikesUntil: 60, seconds: 800)
        let adaptive = wifi.run(ResilientPlayout(minimumFrames: 32, adapt: .adaptive, history: JitterHistory()), seed: 3)
        let growOnly = wifi.run(ResilientPlayout(minimumFrames: 32, adapt: .growOnly), seed: 3)
        #expect(growOnly.stats.targetMs > 200, "\(growOnly.stats)")
        #expect(adaptive.stats.targetMs < 15, "\(adaptive.stats)")
    }

    @Test func historyCoversAllButTheWorstSeconds() {
        let history = JitterHistory(budget: 2)
        // 600 seconds of 10 ms, three of them 300 ms.
        for second in 0..<601 {
            let worst = [100, 300, 500].contains(second) ? 0.3 : 0.01
            history.note(worst, at: Double(second))
        }
        // Two seconds written off, the third covered.
        #expect(history.allowance == 0.3)
        let calmer = JitterHistory(budget: 2)
        for second in 0..<601 { calmer.note([100, 300].contains(second) ? 0.3 : 0.01, at: Double(second)) }
        #expect(calmer.allowance == 0.01)
        #expect(calmer.peak == 0.3)
    }

    @Test func stallsCostOnlyTheirOwnLength() {
        // A 300 ms stall: playback waits for the held-back audio rather than skipping past it.
        let playout = ResilientPlayout(minimumFrames: 32)
        var samples = [Float](repeating: 0.1, count: 256)
        var left = [Float](repeating: 0, count: 128), right = left
        var arrivals: [(Double, Int)] = []
        for n in 0..<3000 {
            let sent = Double(n) * 128 / 48_000
            // Everything sent during the stall comes in a burst, in order, then the rest as usual.
            let arrival = sent <= 3 ? sent + 0.001 : sent < 3.3 ? 3.3 + 0.00001 * Double(n) : max(sent + 0.001, 3.32)
            arrivals.append((arrival, n))
        }
        arrivals.sort { $0.0 < $1.0 }
        var next = 0
        var now = 0.0
        while now < 8 {
            while next < arrivals.count, arrivals[next].0 <= now {
                let n = arrivals[next].1
                playout.receive(AudioPacketHeader(streamID: 1, sequence: UInt32(n), sampleTime: UInt64(n * 128), sampleRate: 48_000, frames: 128),
                                samples: &samples, arrival: arrivals[next].0)
                next += 1
            }
            playout.render(left: &left, right: &right, frames: 128, now: now)
            now += 128.0 / 48_000
        }
        // Silent for about the stall, and nothing that came in thrown away.
        #expect(playout.stats.late == 0, "\(playout.stats)")
        #expect(playout.stats.missingMs > 250 && playout.stats.missingMs < 350, "\(playout.stats)")
    }

    @Test func growOnlyStartsFromWhatItLearned() {
        let playout = ResilientPlayout(minimumFrames: 32, adapt: .growOnly, history: { let h = JitterHistory(); h.peak = 0.05; return h }())
        let result = StreamSimulation(jitter: 0.001, seconds: 30).run(playout)
        #expect(result.stats.targetMs > 60)
        #expect(result.stats.underruns == 0)
    }

    @Test func lostPacketsAreConcealedNotFatal() {
        let result = StreamSimulation(lossRate: 0.01, seconds: 20).run(ResilientPlayout(minimumFrames: 32))
        // Each loss is faded over (whether it shows as lost or, right at the edge, as an underrun), and loss
        // isn't jitter, so the buffer doesn't grow for it.
        #expect(result.stats.lost + result.stats.underruns > 30)
        #expect(result.stats.targetMs < 6)
        #expect(result.stats.playing)
    }

    @Test func startsOverWhenTheStreamRestarts() {
        let playout = ResilientPlayout(minimumFrames: 32)
        _ = StreamSimulation(seconds: 2).run(playout)
        var samples = [Float](repeating: 0.1, count: 256)
        var left = [Float](repeating: 0, count: 128), right = left
        for n in 0..<150 {
            let header = AudioPacketHeader(streamID: 2, sequence: UInt32(n), sampleTime: UInt64(n * 128), sampleRate: 44_100, frames: 128)
            playout.receive(header, samples: &samples, arrival: 100 + Double(n) * 128 / 44_100)
            playout.render(left: &left, right: &right, frames: 128, now: 100 + Double(n) * 128 / 44_100 + 0.0001)
        }
        #expect(playout.stats.sampleRate == 44_100)
        #expect(playout.stats.playing)
        #expect(abs(left[100] - 0.1) < 1e-3)
    }
}

@Suite struct PacketizerTimelineTests {
    @Test func followsTheDeviceTimelineAcrossSkips() {
        let packetizer = Packetizer(framesPerPacket: 128, sampleRate: 48_000, streamID: 3)
        let audio = [Float](repeating: 0.5, count: 512)
        packetizer.append(left: audio, right: audio, frames: 256, inputTime: 1_000)
        packetizer.append(left: audio, right: audio, frames: 256, inputTime: 1_256)
        // The device skipped 512 frames (and this buffer starts mid-packet relative to the old timeline).
        packetizer.append(left: audio, right: audio, frames: 256, inputTime: 2_024)
        var times: [UInt64] = []
        while packetizer.packets.pop({ times.append(StreamWire.audioHeader($0)!.sampleTime) }) {}
        #expect(times == [0, 128, 256, 384, 1_024, 1_152])
        #expect(packetizer.discontinuities == 1)
    }
}

@Suite struct ResendTests {
    @Test func asksForGapsOnceThenRetriesThenGivesUp() {
        var tracker = ResendTracker(retryInterval: 0.004, giveUpAfter: 0.02, maxAttempts: 3)
        #expect(tracker.received(10, resent: false, at: 0).isEmpty)
        #expect(tracker.received(13, resent: false, at: 0.001) == [11, 12])
        // 12 comes back; 11 doesn't.
        #expect(tracker.received(12, resent: true, at: 0.002).isEmpty)
        #expect(tracker.recovered == 1)
        #expect(tracker.due(at: 0.003).isEmpty)
        #expect(tracker.due(at: 0.0055) == [11])
        #expect(tracker.due(at: 0.0096) == [11])
        #expect(tracker.due(at: 0.014).isEmpty)  // three attempts made: given up
        #expect(tracker.abandoned == 1)
        #expect(tracker.waiting == 0)
    }

    @Test func aReorderedOriginalCancelsTheRequest() {
        var tracker = ResendTracker()
        _ = tracker.received(1, resent: false, at: 0)
        #expect(tracker.received(3, resent: false, at: 0) == [2])
        _ = tracker.received(2, resent: false, at: 0.001)
        #expect(tracker.waiting == 0)
        #expect(tracker.recovered == 0)
    }

    @Test func aBigJumpIsANewStreamNotLoss() {
        var tracker = ResendTracker()
        _ = tracker.received(5, resent: false, at: 0)
        #expect(tracker.received(5_000, resent: false, at: 0.01).isEmpty)
        // The sender started over, lower down.
        #expect(tracker.received(3, resent: false, at: 0.02).isEmpty)
        #expect(tracker.received(5, resent: false, at: 0.03) == [4])

        var wrapping = ResendTracker()
        _ = wrapping.received(UInt32.max - 1, resent: false, at: 0)
        #expect(wrapping.received(1, resent: false, at: 0.01) == [UInt32.max, 0])
    }

    @Test func historyResendsMarkedCopies() {
        let history = PacketHistory(capacity: 8)
        let samples = [Float](repeating: 0.25, count: 256)
        var datagram = [UInt8](repeating: 0, count: StreamWire.maxDatagram)
        for seq in UInt32(0)..<10 {
            let size = datagram.withUnsafeMutableBytes {
                StreamWire.writeAudio(AudioPacketHeader(streamID: 1, sequence: seq, sampleTime: UInt64(seq) * 128, sampleRate: 48_000, frames: 128),
                                      samples: samples, to: $0.baseAddress!)
            }
            datagram.withUnsafeBytes { history.store(UnsafeRawBufferPointer(rebasing: $0[0..<size])) }
        }
        var got: AudioPacketHeader?
        history.resend(9) { got = StreamWire.audioHeader($0) }
        #expect(got?.sequence == 9 && got?.resent == true)
        var old = false
        history.resend(1) { _ in old = true }  // overwritten by 9
        #expect(!old)
    }

    @Test func resendingRecoversMostLosses() {
        let lossy = StreamSimulation(driftPPM: 20, jitter: 0.001, lossRate: 0.02, seconds: 30)
        var withResend = lossy
        withResend.resendRoundTrip = 0.001
        let plain = lossy.run(ResilientPlayout(minimumFrames: 64))
        let playout = ResilientPlayout(minimumFrames: 64)
        playout.setResendRoundTrip(0.001)
        let recovered = withResend.run(playout)
        let before = plain.stats.lost + plain.stats.underruns
        let after = recovered.stats.lost + recovered.stats.underruns
        #expect(before > 150)
        #expect(after * 20 < before, "\(before) → \(after)")
        // It keeps room for one packet and the round trip (plus a margin), not more: resends don't count as jitter.
        #expect(recovered.stats.targetMs < plain.stats.targetMs + 2.7 + 2 + 0.5, "\(plain.stats.targetMs) → \(recovered.stats.targetMs)")
    }
}


@Suite struct PeakLevelTests {
    @Test func keepsTheLoudestUntilTaken() {
        let levels = PeakLevels()
        let quiet = [Float](repeating: 0.1, count: 64), loud = [Float](repeating: -0.5, count: 64), silent = [Float](repeating: 0, count: 64)
        levels.record(left: loud, right: quiet, frames: 64)
        levels.record(left: quiet, right: silent, frames: 64)
        let first = levels.take()
        #expect(abs(first.left - -6.02) < 0.01)
        #expect(abs(first.right - -20) < 0.01)
        #expect(levels.take() == (left: -160, right: -160))
        #expect(levels.takeIfFresh() == nil)
        levels.record(left: silent, right: silent, frames: 64)
        #expect(levels.takeIfFresh()! == (left: -160, right: -160))
    }
}

@Suite struct FrameFIFOTests {
    @Test func passesFramesInOrderAndDropsTheOldestWhenBehind() {
        let fifo = FrameFIFO(capacity: 19_456)
        let ramp = (0..<3_000).map(Float.init)
        fifo.write(left: ramp, right: ramp.map { -$0 }, frames: 3_000)
        var l = [Float](repeating: 0, count: 8_192), r = l
        #expect(fifo.read(into: &l, &r, max: 1_000) == 1_000)
        #expect(l[999] == 999 && r[999] == -999)
        #expect(fifo.read(into: &l, &r, max: 8_192) == 2_000)
        #expect(l[0] == 1_000)
        #expect(fifo.read(into: &l, &r, max: 8_192) == 0)
        // Far behind: only the newest (capacity - 16384) frames come out.
        for _ in 0..<3 { fifo.write(left: ramp, right: ramp, frames: 3_000) }
        #expect(fifo.read(into: &l, &r, max: 8_192) == 3_072)
        #expect(l[3_071] == 2_999)
    }
}

@Suite struct StreamGateTests {
    private func header(_ seq: UInt32, id: UInt16 = 1, time: UInt64? = nil, rate: UInt32 = 48_000) -> AudioPacketHeader {
        AudioPacketHeader(streamID: id, sequence: seq, sampleTime: time ?? UInt64(seq) * 128, sampleRate: rate, frames: 128)
    }

    private func locked() -> StreamGate {
        var gate = StreamGate()
        for s in UInt32(0)..<8 { _ = gate.admit(header(s)) }
        return gate
    }

    @Test func locksAfterEightConsistentPackets() {
        var gate = StreamGate()
        let admitted = (UInt32(0)..<10).map { gate.admit(header($0)) }
        #expect(admitted == [false, false, false, false, false, false, false, true, true, true])
    }

    @Test func letsReorderingResendsAndSkipsThrough() {
        var gate = locked()
        let results = [
            gate.admit(header(9)),
            gate.admit(header(8)),                            // late / resent
            gate.admit(header(10, time: 10 * 128 + 4_800)),   // the input skipped 0.1 s
            gate.admit(header(11, time: 11 * 128 + 4_800)),
        ]
        #expect(results == [true, true, true, true])
    }

    @Test func oneForgedPacketChangesNothing() {
        var gate = locked()
        let results = [
            gate.admit(header(8 + 1 << 30)),                 // sequence far ahead (would mute raw)
            gate.admit(header(8, time: UInt64.max - 10)),    // absurd time (would overflow)
            gate.admit(header(8, id: 2)),                    // another stream ID
            gate.admit(header(8, rate: 44_100)),             // another rate
            gate.admit(header(8)),
            gate.admit(header(9)),
        ]
        #expect(results == [false, false, false, false, true, true])
    }

    @Test func aRealRestartTakesOverAfterEightPackets() {
        var gate = locked()
        let restarted = (UInt32(0)..<8).map { gate.admit(header(500 + $0, id: 7, time: UInt64($0) * 128, rate: 44_100)) }
        #expect(restarted.last == true && restarted.dropLast().allSatisfy { !$0 })
        let old = gate.admit(header(9, id: 1))  // the old stream is gone
        #expect(!old)
    }
}

@Suite struct StreamCipherTests {
    static let cipher = StreamCipher(password: "turntable")!

    private func audioDatagram(frames: Int) -> [UInt8] {
        let samples = [Float](repeating: 0.3, count: frames * 2)
        var datagram = [UInt8](repeating: 0, count: StreamWire.maxDatagram)
        let size = datagram.withUnsafeMutableBytes {
            StreamWire.writeAudio(AudioPacketHeader(streamID: 4, sequence: 9, sampleTime: 1_152, sampleRate: 48_000, frames: frames),
                                  samples: samples, to: $0.baseAddress!)
        }
        return Array(datagram[0..<size])
    }

    @Test func sealsAndOpensWithTheSamePassword() {
        let plain = audioDatagram(frames: 128)
        let sealed = plain.withUnsafeBytes { Self.cipher.seal($0) }!
        sealed.withUnsafeBytes { bytes in
            #expect(StreamCipher.isSealed(bytes))
            #expect(StreamWire.kind(of: bytes) == .audio)
            #expect(StreamWire.audioHeader(bytes) == nil)  // nothing reads a sealed packet as audio
            #expect(Self.cipher.open(bytes).map(Array.init) == plain)
            #expect(StreamCipher(password: "turntables")!.open(bytes) == nil)
        }
    }

    @Test func rejectsTamperingWithTheHeaderOrBody() {
        var sealed = Array(audioDatagram(frames: 128).withUnsafeBytes { Self.cipher.seal($0) }!)
        sealed[5] = StreamWire.Kind.resentAudio.rawValue | 0x80
        #expect(sealed.withUnsafeBytes { Self.cipher.open($0) } == nil)
        sealed = Array(audioDatagram(frames: 128).withUnsafeBytes { Self.cipher.seal($0) }!)
        sealed[100] ^= 1
        #expect(sealed.withUnsafeBytes { Self.cipher.open($0) } == nil)
    }

    @Test func theLargestPacketStillFitsOneFrameSealed() {
        let sealed = audioDatagram(frames: StreamWire.maxFramesPerPacket).withUnsafeBytes { Self.cipher.seal($0) }!
        #expect(sealed.count <= StreamWire.maxDatagram)
        #expect(StreamCipher(password: "") == nil)
    }
}

@Suite struct StreamTraceTests {
    @Test func linesRoundTrip() {
        var header = AudioPacketHeader(streamID: 7, sequence: 42, sampleTime: 1_234_567_890_123, sampleRate: 48_000, frames: 128)
        header.resent = true
        let entry = StreamTrace.Entry(arrival: 123.456789, header: header)
        let parsed = StreamTrace.parse(StreamTrace.columns + "\n" + StreamTrace.line(entry) + "\n")
        #expect(parsed == [entry])
    }

    @Test func replayingACleanTracePlaysWithoutDropouts() {
        let entries = (0..<3750).map { n in
            StreamTrace.Entry(arrival: 1000 + Double(n) * 128 / 48_000 + 0.001,
                              header: AudioPacketHeader(streamID: 1, sequence: UInt32(n), sampleTime: UInt64(n * 128), sampleRate: 48_000, frames: 128))
        }
        let result = StreamReplay.run(entries, into: ResilientPlayout(minimumFrames: 96, adapt: .adaptive))
        #expect(result.dropouts == 0, "\(result.stats)")
        #expect(result.averageBufferMs < 10)
    }

    /// Compares the ways the buffer can come down on recorded traces:
    /// `STREAM_TRACES=~/Library/Caches/Thuner/stream-traces swift test --filter compareRecordedTraces`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STREAM_TRACES"] != nil))
    func compareRecordedTraces() throws {
        let folder = URL(fileURLWithPath: (ProcessInfo.processInfo.environment["STREAM_TRACES"]! as NSString).expandingTildeInPath)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "csv" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for file in files {
            let entries = StreamTrace.parse(try String(contentsOf: file, encoding: .utf8))
            guard entries.count > 1000 else { continue }
            print("\n\(file.lastPathComponent): \(entries.count) packets")
            // STREAM_BUDGETS=0,1,2,5: adaptive with each glitch budget too.
            let budgets = (ProcessInfo.processInfo.environment["STREAM_BUDGETS"] ?? "").split(separator: ",").compactMap { Int($0) }
            for budget in budgets {
                let r = StreamReplay.run(entries) { ResilientPlayout(minimumFrames: 96, adapt: .adaptive, history: $0 ?? JitterHistory(budget: budget)) }
                print(String(format: "  budget %-2d %6.0f s  buffer avg %6.1f ms, max %6.1f ms  missing %6.0f ms in %d glitches (lost %d, stalls %d, late %d)",
                             budget, r.seconds, r.averageBufferMs, r.maxBufferMs, r.stats.missingMs, r.stats.lost + r.stats.underruns, r.stats.lost, r.stats.underruns, r.stats.late))
            }
            // STREAM_RAW_MARGINS=5,20,50: raw with each safety margin (ms) too.
            let margins = (ProcessInfo.processInfo.environment["STREAM_RAW_MARGINS"] ?? "").split(separator: ",").compactMap { Double($0) }
            for ms in margins {
                let r = StreamReplay.run(entries) { _ in RawPlayout(targetFrames: Int(ms * 48)) }
                print(String(format: "  raw %3.0f ms %6.0f s  buffer avg %6.1f ms, max %6.1f ms  missing %6.0f ms in %d glitches (lost %d, underruns %d, late %d)",
                             ms, r.seconds, r.averageBufferMs, r.maxBufferMs, r.stats.missingMs, r.stats.lost + r.stats.underruns + r.stats.late, r.stats.lost, r.stats.underruns, r.stats.late))
            }
            for adapt in BufferAdapt.allCases {
                let verbose = ProcessInfo.processInfo.environment["STREAM_TRACE_EVERY"].flatMap(Double.init) ?? 0
                let r = StreamReplay.run(entries, every: verbose, progress: { t, s in
                    print(String(format: "    %6.0f s %@ buffer %6.1f/%6.1f ms jitter %6.1f late %d lost %d underruns %d", t,
                                 s.playing ? "playing" : "waiting", s.bufferedMs, s.targetMs, s.jitterMs, s.late, s.lost, s.underruns))
                }) { ResilientPlayout(minimumFrames: 96, adapt: adapt, history: $0) }
                print(String(format: "  %-9@ %6.0f s  buffer avg %6.1f ms, max %6.1f ms  missing %6.0f ms in %d glitches (lost %d, stalls %d, late %d)",
                             adapt.rawValue, r.seconds, r.averageBufferMs, r.maxBufferMs, r.stats.missingMs, r.stats.lost + r.stats.underruns, r.stats.lost, r.stats.underruns, r.stats.late))
            }
        }
    }
}
