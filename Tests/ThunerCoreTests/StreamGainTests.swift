import Foundation
import Testing
@testable import ThunerCore

@Suite struct StreamGainTests {
    @Test func boostsQuietSamplesExactly() {
        let gain = StreamGain.linear(dB: 12)
        #expect(abs(gain - 3.981) < 0.001)
        #expect(abs(StreamGain.apply(0.1, gain: gain) - 0.3981) < 0.0001)
        #expect(abs(StreamGain.apply(-0.2, gain: gain) + 0.7962) < 0.0001)
        #expect(StreamGain.apply(0.5, gain: 1) == 0.5)
    }

    @Test func limiterNeverReachesFullScaleAndBendsSmoothly() {
        let gain = StreamGain.linear(dB: 18)
        var previous: Float = 0
        for i in 1...2000 {
            let x = Float(i) / 1000  // up to 2.0 before the gain
            let y = StreamGain.apply(x, gain: gain)
            #expect(y <= 1 && y >= previous)  // never past full scale, never folds back
            #expect(StreamGain.apply(-x, gain: gain) == -y)
            previous = y
        }
        // Continuous at the knee.
        let k = StreamGain.knee
        #expect(abs(StreamGain.apply(k + 0.0001, gain: 1) - (k + 0.0001)) < 0.0002)
    }

    @Test func gainIsClampedAndMetersFollow() {
        #expect(StreamGain.linear(dB: -6) == 1)
        #expect(abs(StreamGain.linear(dB: 40) - StreamGain.linear(dB: StreamGain.maxDB)) < 1e-6)
        #expect(StreamGain.meterDB(-18, gainDB: 12) == -6)
        #expect(StreamGain.meterDB(-6, gainDB: 12) == 0)
        #expect(StreamGain.meterDB(-160, gainDB: 12) == -160)
        #expect(StreamGain.meterDB(-20, gainDB: 0) == -20)
    }

    @Test func packetizerAppliesTheGain() {
        let packetizer = Packetizer(framesPerPacket: 128, sampleRate: 48_000, streamID: 5)
        packetizer.setGain(dB: 6)
        let left = [Float](repeating: 0.25, count: 128)
        let right = [Float](repeating: 0.9, count: 128)
        #expect(packetizer.append(left: left, right: right, frames: 128) == 1)
        var decoded = [Float](repeating: 0, count: 256)
        while packetizer.packets.pop({ bytes in
            let header = StreamWire.audioHeader(bytes)!
            StreamWire.readSamples(bytes, header: header, into: &decoded)
        }) {}
        #expect(abs(decoded[0] - 0.25 * StreamGain.linear(dB: 6)) < 0.0001)
        #expect(decoded[1] <= 1 && decoded[1] > StreamGain.knee)  // 0.9 × 2, limited
        packetizer.setGain(dB: 0)
        #expect(packetizer.gain == 1)
    }
}
