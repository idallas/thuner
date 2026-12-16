import Foundation

/// A recording of when each stream packet arrived, so buffer settings can be compared on the same network
/// conditions afterwards (`StreamReplay`). Recorded by the receiver with
/// `defaults write com.idallas.thuner recordStreamTrace -bool YES`; one CSV line per audio packet.
public enum StreamTrace {
    public struct Entry: Sendable, Equatable {
        /// When it came off the network, seconds on the receiver's steady clock.
        public var arrival: Double
        public var header: AudioPacketHeader

        public init(arrival: Double, header: AudioPacketHeader) {
            self.arrival = arrival
            self.header = header
        }
    }

    public static let columns = "arrival,stream,sequence,sampleTime,sampleRate,frames,resent"

    public static func line(_ entry: Entry) -> String {
        let h = entry.header
        return "\(String(format: "%.6f", entry.arrival)),\(h.streamID),\(h.sequence),\(h.sampleTime),\(h.sampleRate),\(h.frames),\(h.resent ? 1 : 0)"
    }

    public static func parse(_ text: String) -> [Entry] {
        text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: ",")
            guard f.count == 7, let arrival = Double(f[0]), let stream = UInt16(f[1]), let sequence = UInt32(f[2]),
                  let sampleTime = UInt64(f[3]), let rate = UInt32(f[4]), let frames = Int(f[5]) else { return nil }
            var header = AudioPacketHeader(streamID: stream, sequence: sequence, sampleTime: sampleTime, sampleRate: rate, frames: frames)
            header.resent = f[6] == "1"
            return Entry(arrival: arrival, header: header)
        }
    }
}

/// Plays a recorded trace through a playout on an ideal output clock, as the receiver would have.
public enum StreamReplay {
    public struct Result: Sendable {
        public var stats: PlayoutStats
        /// The buffer's level, averaged over the time it was playing (ms).
        public var averageBufferMs: Double
        public var maxBufferMs: Double
        /// Audio that went missing: late and lost packets plus underruns.
        public var dropouts: Int { stats.late + stats.lost + stats.underruns }
        /// Seconds of trace played.
        public var seconds: Double
    }

    /// `resendRoundTrip`: what the receiver would have told the playout about resends (nil: none).
    public static func run(_ entries: [StreamTrace.Entry], into playout: Playout, renderFrames: Int = 128,
                           resendRoundTrip: Double? = 0.005, every: Double = 0,
                           progress: ((Double, PlayoutStats) -> Void)? = nil) -> Result {
        run(entries, renderFrames: renderFrames, resendRoundTrip: resendRoundTrip, every: every, progress: progress) { _ in playout }
    }

    /// As the receiver does: after 2 s without packets the output closes, and the next packet starts a new playout
    /// (`make`, given what the last one learned). Stats are added up across them.
    public static func run(_ entries: [StreamTrace.Entry], renderFrames: Int = 128, resendRoundTrip: Double? = 0.005,
                           every: Double = 0, progress: ((Double, PlayoutStats) -> Void)? = nil,
                           make: (JitterHistory?) -> Playout) -> Result {
        guard let first = entries.first else { return Result(stats: PlayoutStats(), averageBufferMs: 0, maxBufferMs: 0, seconds: 0) }
        let sorted = entries.sorted { $0.arrival < $1.arrival }
        let rate = Double(first.header.sampleRate)
        let period = Double(renderFrames) / rate
        var left = [Float](repeating: 0, count: renderFrames), right = left
        let silence = [Float](repeating: 0, count: 2 * 1024)
        var total = PlayoutStats()
        var memory: JitterHistory?
        var playout: Playout?
        var lastPacket = first.arrival
        var now = first.arrival
        var index = 0
        var bufferSum = 0.0, samples = 0, most = 0.0, played = 0.0
        var lastReport = -Double.infinity

        func retire() {
            guard let old = playout else { return }
            let s = old.stats
            total.received += s.received
            total.late += s.late
            total.lost += s.lost
            total.underruns += s.underruns
            total.missingFrames += s.missingFrames
            total.sampleRate = s.sampleRate
            if let resilient = old as? ResilientPlayout { memory = resilient.learned }
            playout = nil
        }
        func combined() -> PlayoutStats {
            var s = playout?.stats ?? total
            if playout != nil {
                s.received += total.received
                s.late += total.late
                s.lost += total.lost
                s.underruns += total.underruns
                s.missingFrames += total.missingFrames
            }
            return s
        }

        while index < sorted.count {
            if playout == nil {
                // Closed: skip ahead to the next packet.
                now = max(now, sorted[index].arrival)
                let p = make(memory)
                if let rtt = resendRoundTrip, let resilient = p as? ResilientPlayout { resilient.setResendRoundTrip(rtt) }
                playout = p
            }
            while index < sorted.count, sorted[index].arrival <= now {
                let e = sorted[index]
                silence.withUnsafeBufferPointer { playout!.receive(e.header, samples: $0.baseAddress!, arrival: e.arrival) }
                lastPacket = e.arrival
                index += 1
            }
            playout!.render(left: &left, right: &right, frames: renderFrames, now: now)
            let stats = playout!.stats
            if stats.playing {
                bufferSum += stats.bufferedMs
                samples += 1
                most = max(most, stats.bufferedMs)
                played += period
            }
            if let progress, every > 0, now - lastReport >= every {
                lastReport = now
                progress(now - first.arrival, combined())
            }
            now += period
            if now - lastPacket > 2 { retire() }
        }
        retire()
        return Result(stats: total, averageBufferMs: samples > 0 ? bufferSum / Double(samples) : 0, maxBufferMs: most, seconds: played)
    }
}
