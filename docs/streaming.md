# How ThUNER's audio streaming works

One ThUNER shares its audio input (usually a turntable on a Mac mini). Another ThUNER on the same network plays it, a few milliseconds behind on Ethernet. This page explains how, for anyone reading the code, writing a compatible receiver, or tuning a setup. To set it up, see [Streaming to another room](https://idallas.com/software/thuner/guide#streaming) in the guide.

The code is in [`Sources/ThunerCore/Streaming`](../Sources/ThunerCore/Streaming): the pure logic, with tests in `Tests/ThunerCoreTests/StreamingTests.swift`. The parts that touch Core Audio and sockets are in [`Sources/Thuner/AudioStream.swift`](../Sources/Thuner/AudioStream.swift) and `DeviceInputTap`/`DeviceOutputTap`.

- [The pieces](#the-pieces)
- [Finding each other](#finding-each-other)
- [The wire format](#the-wire-format)
- [Sending](#sending)
- [Receiving: two playout methods](#receiving-two-playout-methods)
- [Following the sender's clock](#following-the-senders-clock)
- [Lost and late packets](#lost-and-late-packets)
- [Silence and idle](#silence-and-idle)
- [The boost](#the-boost)
- [The stream password](#the-stream-password)
- [Where the latency goes](#where-the-latency-goes)
- [Wi-Fi](#wi-fi)
- [Measuring and tuning](#measuring-and-tuning)
- [Not done yet](#not-done-yet)

## The pieces

```
 Sender (the Mac with the turntable)                Receiver (the Mac in the kitchen)

 input device                                       output device
   │ Core Audio IOProc, 128-frame I/O buffer          ▲ Core Audio IOProc
   ▼                                                  │
 DeviceInputTap ──► Packetizer ──► SPSCRing           Playout (raw or resilient)
   (real-time thread)   │  boost, 24-bit,             ▲  render thread: drains the ring,
                        │  128-frame packets          │  places packets, fills the output
                        ▼                             │
                  sending thread ── UDP :47476 ──► network thread ──► StreamGate ──► SPSCRing
                        ▲                             │
                        └──── subscribe, resend ◄─────┘   (about once a second; resends as needed)
```

- **Uncompressed:** 24-bit stereo PCM at the input's own sample rate. At 48 kHz that's about 2.4 Mbit/s per listener, which any home network carries easily. Compression would cost latency and CPU for little gain on Ethernet (see [Not done yet](#not-done-yet)).
- **No locks or allocation on the audio threads.** The capture thread hands finished packets to the sending thread through a single-producer, single-consumer ring (`SPSCRing`), and the network thread hands received ones to the output's render thread the same way. The playouts are only ever touched from the render thread.
- **Core Audio IOProcs, not AVAudioEngine.** AVAudioEngine hands input over in 512-frame batches whatever the device runs at, which adds ~10 ms. An IOProc on the device at a 128-frame I/O buffer gets every 128 frames as they come. IOProcs also switch off the direction they don't use (`kAudioDevicePropertyIOProcStreamUsage`), so playing to an interface that also has inputs doesn't count as recording.

## Finding each other

ThUNERs find each other over Bonjour (`PeerLink`, the same discovery the other features use). The sender only answers ThUNERs it found that way, or this Mac itself for a loopback test, so nothing else on the network can ask for the audio. It sends to at most four listeners at once, one per IP address.

Nothing is sent until a receiver subscribes, and it has to keep subscribing: about once a second. A listener not heard from for 4 seconds is dropped. Unsubscribing stops it at once.

A Mac on both Ethernet and Wi-Fi has two addresses. The receiver follows the address the sender actually sends from, and `PeerLink` resolves again when a message comes from an address it doesn't know.

## The wire format

UDP port **47476**. Every datagram starts with the same six bytes:

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 4 | magic `0x54485341` ("THSA"), little-endian |
| 4 | 1 | version, `1` |
| 5 | 1 | kind (top bit set: sealed with the stream password) |

All numbers are little-endian. The kinds:

| Kind | Direction | Body |
| --- | --- | --- |
| 1 `audio` | sender → receiver | an audio packet (below) |
| 2 `subscribe` | receiver → sender | JSON: `host`, `method` (`raw` or `resilient`), `sentAt` (the receiver's clock, echoed back to time the round trip) |
| 3 `status` | sender → receiver | JSON, in answer to each subscribe: `host`, `sharing`, `source` (the input's name), `sampleRate`, `framesPerPacket`, `captureLatencyFrames`, `echo`, `idle`, `password` (`needed` or `notSet` when the passwords don't match), `link` (`wifi` or `wired`) |
| 4 `unsubscribe` | receiver → sender | JSON, as subscribe |
| 5 `resend` | receiver → sender | JSON: `sequences`, the packets to send again |
| 6 `resentAudio` | sender → receiver | an audio packet sent again on request, laid out exactly like `audio` |
| 7 `levels` | sender → receiver | JSON: `left`, `right`, the input's peak dBFS since the last one |

An audio packet is a 28-byte header and the samples:

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 6 | magic, version, kind (as above) |
| 6 | 1 | channels, `2` |
| 7 | 1 | bits per sample, `24` |
| 8 | 4 | sequence number, one per packet, wrapping |
| 12 | 8 | sample time: the sender's frame count at the packet's first frame |
| 20 | 4 | sample rate, Hz |
| 24 | 2 | frames in this packet (128 normally, at most 232) |
| 26 | 2 | stream ID |
| 28 | frames × 6 | interleaved stereo samples, 24-bit signed, little-endian |

- **The stream ID** is new each time the sender starts a stream (counting on from a random start, so a restart never reuses the last one). A new ID means the receiver starts over.
- **Packets stay inside one Ethernet frame** (1,472 bytes of UDP payload), sealed or not, so they're never fragmented: 232 frames is the most that fits with the password's overhead.
- The sequence number and the sample time both advance for every packet, even one the sender had to drop, so to the receiver a dropped packet simply looks lost. The sample time can also jump ahead on its own (see below).

## Sending

`Packetizer` runs on the input device's real-time thread. It collects frames into 128-frame packets (2.7 ms at 48 kHz), applies [the boost](#the-boost), encodes 24-bit samples and queues the finished datagram. A dedicated thread sends each one to every listener, and keeps the last 512 (about 1.4 s) for resending.

**Timestamps come from the device, not from counting.** Each buffer from the input comes with the device's own sample time. If the device skips (an overload, a buffer size change), the packetizer jumps the stream's sample time by the same amount and starts a fresh packet. The receiver then hears a short gap where the skip was, instead of everything after it arriving late for good.

## Receiving: two playout methods

The network thread reads each datagram, opens it if there's a password, and checks it with `StreamGate`: does it belong to the stream being played? The gate locks onto a stream (its ID, rate, sequence and timeline) and lets through packets that fit: reordered ones, resends, and the sender's own timeline skips. A different stream takes over only after 8 packets in a row that agree, so one stray or forged datagram can't reset or mute playback. Packets that pass go through a ring to the output's render thread, which feeds them to the chosen playout.

The listening Mac chooses the method (Settings → Streaming → Method). The sender sends the same packets either way.

**Raw** (`RawPlayout`) is a FIFO. Packets go in in arrival order and play once one output buffer plus a small margin (5 ms by default) has built up. It never resamples when the rates match: samples come out exactly as sent. A packet that comes late or out of order can't be put back, so on anything but a quiet wired network it drops out. It's the lowest latency there is.

**Resilient** (`ResilientPlayout`, the default) works like SonoBus:

- **Packets go where their timestamp says,** in a ring of 131,072 frames (2.7 s at 48 kHz), so reordered packets just fill in, and a slot that never got its packet reads as missing.
- **The buffer follows the network.** For each packet it measures the transit time (arrival time minus its place in the stream) against the quickest one over the last few seconds. That lateness is the jitter, and the buffer aims to cover it, plus one output buffer, plus a floor (2 ms by default).
- **How it comes back down** after a spike is the **Priority** setting (`BufferAdapt`):
  - **Lower delay** (`quick`): holds a peak for 5 s, then halves it every 5 s.
  - **Balanced** (`adaptive`, the default): `JitterHistory` keeps the worst lateness of each second over the last 10 minutes of audio, and covers all but the worst couple of seconds. A pattern that keeps coming back is covered within seconds, a one-off stall costs one glitch instead of holding the buffer up for ten minutes, and once the network calms down the bad seconds age out and the buffer shrinks.
  - **Fewer glitches** (`growOnly`): never shrinks while listening.
- **Lost audio fades** out and back in rather than clicking.
- **A stall is waited out.** When everything stops arriving for a moment (Wi-Fi does this), playback holds its place and carries on where it stopped when the held-back audio arrives, instead of skipping past it and throwing it away. Only a gap of over a second counts as the stream stopping.
- **What it learned carries over** to the next playout of the same stream, since the output closes between sides of a record. Listening again starts fresh.

## Following the sender's clock

The two Macs' audio clocks never run at quite the same speed: tens of parts per million apart is normal, which is a few frames a second. Left alone, the receiver's buffer would slowly fill up or run dry.

Neither method measures the buffer by its raw fill, which jumps by a whole packet at every arrival and wanders as arrivals slide past the output's requests. Both measure it against a continuous estimate of where the sender is now: raw as if each packet trickled in over its own length, resilient from the quickest recent transit time. That keeps the measurement steady to within a frame.

- **Raw** checks its average fill 20 times a second. When it strays a few frames from the target, it drops or repeats one frame, spread over a 16-sample crossfade so nothing clicks. That keeps up with clocks up to about 400 ppm apart at 48 kHz.
- **Resilient** reads at a rate a little either side of 1 (at most 0.5%, only while catching up; normally a few hundred ppm), steered by how far the buffer is from its target, with four-point Hermite interpolation. The steering is a PI controller that only integrates near the target, so a change of target doesn't wind it up. Over time the buffer can't grow or shrink for good, so the average read rate is the clock difference itself, shown as drift in the Stream window.

If the output device runs at a different sample rate from the stream, both read at that ratio: raw with linear interpolation, resilient with the same steering on top.

## Lost and late packets

Resilient asks for lost packets again (`ResendTracker` on the receiver, `PacketHistory` on the sender). A gap in the sequence numbers is asked for at once, again after 4 ms if it hasn't come, up to three times, and given up after 60 ms. A sender answers at most 200 resend requests a second per listener.

Resends only help if they arrive before their audio is due, so after a loss the buffer also keeps room for one packet (a loss is only noticed when the next one arrives) plus the measured round trip, for 15 seconds. A resent packet doesn't count towards the jitter, since it's a round trip late by design, and a resent copy of audio already played isn't counted as missed.

The Stream window counts what was actually not heard (`missingFrames`), not just packets that went missing on the way.

## Silence and idle

- **Between records,** the sender keeps measuring. After 60 s below the input's silence threshold it stops sending audio, and says `idle` in its status. It starts again on the first louder reading.
- **The receiver closes its output** after 2 s without audio and opens it again on the next packet, so no audio device is held open playing silence.
- **Levels** go out 20 times a second while there's sound, and twice a second while idle at or below −60 dB, so the receiver's meters show the sender's input even when no audio is being sent.

## The boost

A turntable at line level peaks around −16 dBFS, 10–12 dB under mastered music. Settings → Streaming → Boost (0 to +18 dB, per input, shown once sharing is on) raises what's sent. `StreamGain` applies it with a soft limiter: plain gain up to −1 dBFS, then a tanh curve, with no look-ahead, so it adds no delay. The boost only applies while the input is above its silence threshold, fading in and out (`StreamGain.Gate`), so the noise between records isn't raised with the music. The levels sent to listeners include it. What the sending Mac listens to, its silence detection and Shazam don't.

## The stream password

Optional, the same on both Macs (Settings → Streaming → Password). With one set, every datagram in both directions is sealed with AES-GCM (`StreamCipher`):

- **The key** is derived from the password with PBKDF2-SHA256, 200,000 rounds, so a captured stream can't be tried against a password list quickly.
- **A sealed datagram** keeps the six-byte header in the clear, with the top bit of the kind set, and authenticates it. Then come a 12-byte nonce, the sealed body and a 16-byte tag: 28 bytes more per packet.
- **A request that isn't sealed with the right password** gets only a plain status saying `password: needed` (or `notSet`, if this Mac has none), so the other Mac can say what's wrong.

Without a password, the audio crosses the network as plain PCM, and only ThUNERs found over Bonjour can subscribe.

## Where the latency goes

The Stream window shows the delay in four parts, measured:

| Part | What it is | Typical, 48 kHz |
| --- | --- | --- |
| Capture | the input device's own latency and its 128-frame I/O buffer, plus filling a packet | ~6 ms |
| Network | half the measured round trip | under 1 ms on Ethernet |
| Buffer | the playout's buffer, beyond the output's own | 2–5 ms on Ethernet; 100–250 ms on Wi-Fi |
| Output | the output device's latency and I/O buffer | a few ms, depending on the device |

On Ethernet at both ends, the total is roughly 10–20 ms: about the delay of standing a few metres further from a speaker.

## Wi-Fi

Measured on 2026-12-16 with the sender on Wi-Fi:

- **AWDL** (the peer-to-peer radio behind AirDrop, Handoff and AirPlay) takes the Wi-Fi radio off the network for about 90 ms every 524 ms. That's 90 ms of jitter all the time. `sudo ifconfig awdl0 down` gets it to about 10 ms, but macOS turns it back on within minutes, even with AirDrop, Handoff and AirPlay Receiver off.
- **Stalls** of 100–450 ms every few minutes, which drain slowly, with a few packets lost.

Replaying those traces, raw had one to three dropouts a second, and resilient held 150–250 ms of buffer with a glitch every minute or two. So: Ethernet for the sending Mac if at all possible, and resilient on anything with Wi-Fi in the path. The sender's status says how it reaches each listener (`link`), and the Stream window and Settings say when either Mac is on Wi-Fi.

## Measuring and tuning

- **The Stream window** (⋯ → Stream…) shows the live meters at both ends, the latency in its four parts, the buffer and its target, jitter, drift, dropouts, resends, and a minute-by-minute chart, with earlier sessions (`StreamSessionRecorder`, `StreamLog`).
- **The log** has the receiver's stats every 10 seconds: `log stream --predicate 'subsystem == "com.idallas.thuner" AND category == "stream"'`.
- **Traces:** `defaults write com.idallas.thuner recordStreamTrace -bool YES` makes the receiver write every packet's arrival to `~/Library/Caches/Thuner/stream-traces/`. `StreamReplay` plays a trace through any playout exactly as the receiver would, so settings can be compared on the same network conditions:

  ```
  STREAM_TRACES=~/Library/Caches/Thuner/stream-traces swift test --filter compareRecordedTraces
  ```

  adding `STREAM_BUDGETS=0,1,2,5` to try Balanced with each glitch budget (seconds of the 10 minutes left uncovered), `STREAM_RAW_MARGINS=5,20,50` to try raw with each safety margin (ms), and `STREAM_TRACE_EVERY=60` for progress every so many seconds.
- **Simulated networks:** `StreamingTests` runs both playouts against drift, jitter, loss, reordering and stalls.

## Not done yet

- Compression (Opus), likely the biggest win on Wi-Fi: a stall's backlog drains barely faster than real time at 2.4 Mbit/s.
- Sharing while listening is paused, and low-latency sharing of the Mac's own audio (System Audio).
- A measured end-to-end delay, rather than the sum of its parts.
