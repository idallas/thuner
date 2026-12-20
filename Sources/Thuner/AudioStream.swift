import AVFoundation
import CoreAudio
import Darwin
import Foundation
import Synchronization
import ThunerCore
import os

/// Sharing this Mac's input with other ThUNERs, as a stream of uncompressed packets over UDP.
///
/// Nothing is sent until another ThUNER subscribes (and keeps subscribing, once a second). Like `PeerLink`, only
/// ThUNERs found over Bonjour (or this Mac itself) may subscribe, so nothing else on the network can ask for the
/// audio. The capture thread hands packets over through the packetizer's queue; a dedicated thread sends them.
final class AudioStreamSender: StreamSink, @unchecked Sendable {
    struct Listener {
        var address: sockaddr_in
        var host: String
        var method: StreamMethod
        var lastSeen: Date
        /// Packets it may still ask to have resent this second.
        var resendBudget = Self.resendsPerSecond
        var budgetSince = Date()
        static let resendsPerSecond = 200
    }
    /// At most this many Macs listening at once (each is a full stream: ~2.4 Mbit/s).
    static let maxListeners = 4

    /// Whether to share at all; when off, subscribers are told so and get nothing. Main thread.
    var sharing = false {
        didSet { if !sharing { listeners.removeAll(); listenersChanged() } }
    }
    /// The input has been silent a while: stop sending audio until it isn't (listeners close their outputs).
    /// Main thread.
    var idle = false {
        didSet {
            guard idle != oldValue else { return }
            shared.withLock { $0.idle = idle }
            log.notice("\(self.idle ? "Input silent; pausing the stream" : "Input back; resuming the stream")")
        }
    }
    /// Decides whether an address belongs to another ThUNER (found over Bonjour). Main thread.
    var isKnownPeer: ((in_addr) -> Bool)?
    /// Called on the main queue with the host names of the Macs listening.
    var onListenersChanged: (([String]) -> Void)?

    private struct Shared {
        var packetizer: Packetizer?
        var source: String?
        var latencyFrames = 0
        var idle = false
        var targets: [sockaddr_in] = []
        /// Packets listeners asked for again, for the sending thread.
        var resends: [(address: sockaddr_in, sequences: [UInt32])] = []
        var cipher: StreamCipher?
        var gainDB = 0.0
        var gateDB: Double?
    }

    /// The stream gain for the input being shared, in dB (0: none; see `StreamGain`). Main thread.
    var gainDB = 0.0 {
        didSet {
            guard gainDB != oldValue else { return }
            let packetizer = shared.withLock { state -> Packetizer? in
                state.gainDB = gainDB
                return state.packetizer
            }
            packetizer?.setGain(dB: gainDB)
        }
    }

    /// The input's silence threshold: the gain only applies above it, so the noise between records isn't
    /// boosted (`StreamGain.Gate`). Main thread.
    var gateDB: Double? {
        didSet {
            guard gateDB != oldValue else { return }
            let packetizer = shared.withLock { state -> Packetizer? in
                state.gateDB = gateDB
                return state.packetizer
            }
            packetizer?.setGateThreshold(dB: gateDB)
        }
    }

    /// The stream password's cipher, if one is set: everything to and from listeners is sealed with it, and
    /// requests that aren't are only told a password is needed. Main thread; changing it drops every listener.
    var cipher: StreamCipher? {
        didSet {
            shared.withLock { $0.cipher = cipher }
            if !listeners.isEmpty {
                listeners.removeAll()
                listenersChanged()
            }
        }
    }
    /// What was sent lately, for resending. Only the sending thread touches it.
    private let history = PacketHistory()
    let levels = PeakLevels()
    private var lastLevels = 0.0
    private var levelsQuiet = false
    private let shared = Mutex(Shared())
    private let ready = DispatchSemaphore(value: 0)
    private var listeners: [String: Listener] = [:]
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var expiry: Timer?
    private var lastLog = Date.distantPast
    private var lastIgnoredLog = Date.distantPast
    private var lastPasswordLog = Date.distantPast

    @MainActor private func reply(_ message: Data, to address: sockaddr_in) {
        if let cipher {
            message.withUnsafeBytes { if let sealed = cipher.seal($0) { UDP.send(fd, sealed, to: address) } }
        } else {
            UDP.send(fd, message, to: address)
        }
    }

    @MainActor private func passwordProblem(_ problem: StreamWire.Status.PasswordProblem, to address: sockaddr_in) {
        if Date().timeIntervalSince(lastPasswordLog) > 10 {
            lastPasswordLog = Date()
            log.notice("Stream request from \(UDP.string(address.sin_addr)) without the right password (\(problem.rawValue))")
        }
        UDP.send(fd, StreamWire.control(.status, StreamWire.Status(host: host, sharing: false, password: problem)), to: address)
    }

    /// Another Mac's name, as it gave it: shown and logged, so kept short and printable.
    private static func displayable(_ host: String) -> String {
        String(String.UnicodeScalarView(host.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(63)))
    }
    private let host = MacName.shown
    private let log = ThunerLogger("stream")

    func start() {
        guard fd < 0 else { return }
        fd = UDP.socket(port: StreamWire.port)
        guard fd >= 0 else {
            log.error("Couldn't open the stream port \(StreamWire.port)")
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.receiveControl() } }
        source.resume()
        self.source = source
        expiry = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.expireListeners() }
        }
        let thread = Thread { [weak self] in self?.sendLoop() }
        thread.name = "ThUNER stream sender"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    // MARK: StreamSink (capture threads)

    func attach(_ packetizer: Packetizer?, source: String?, latencyFrames: Int) {
        let (gainDB, gateDB) = shared.withLock {
            $0.packetizer = packetizer
            $0.source = source
            $0.latencyFrames = latencyFrames
            return ($0.gainDB, $0.gateDB)
        }
        packetizer?.setGain(dB: gainDB)
        packetizer?.setGateThreshold(dB: gateDB)
        ready.signal()
    }

    func packetsReady() { ready.signal() }

    private func sendLoop() {
        let fd = self.fd
        while true {
            ready.wait()
            let (packetizer, targets, idle, resends, cipher) = shared.withLock { state in
                defer { state.resends.removeAll(keepingCapacity: true) }
                return (state.packetizer, state.targets, state.idle, state.resends, state.cipher)
            }
            guard let packetizer else { continue }
            // Sealed once per packet (not per listener) when there's a stream password.
            func send(_ bytes: UnsafeRawBufferPointer, to addresses: [sockaddr_in]) {
                if let cipher {
                    cipher.seal(bytes)?.withUnsafeBytes { sealed in for a in addresses { Self.send(fd, sealed, to: a) } }
                } else {
                    for a in addresses { Self.send(fd, bytes, to: a) }
                }
            }
            // Always drain, even with nobody listening (or nothing to hear), so sending resumes with fresh audio.
            while packetizer.packets.pop({ bytes in
                guard !idle else { return }
                history.store(bytes)
                send(bytes, to: targets)
            }) {}
            for request in resends {
                for sequence in request.sequences {
                    history.resend(sequence) { send($0, to: [request.address]) }
                }
            }
            // The input's levels for meters on the other side, idle or not (the capture keeps waking this thread):
            // 20 a second, or twice a second while idle and quiet, which is enough to show it's there (listeners
            // count a source gone after a second without) without waking them 20 times a second all day.
            let now = HostClock.now()
            if now - lastLevels >= (idle && levelsQuiet ? 0.5 : 0.05), !targets.isEmpty {
                lastLevels = now
                let peak = levels.take()
                levelsQuiet = max(peak.left, peak.right) <= -60
                // What listeners hear: the input's peaks with the stream gain added, while it's above the silence
                // threshold (the gate leaves the noise between records alone).
                let (gain, gate) = shared.withLock { ($0.gainDB, $0.gateDB) }
                let loud = max(peak.left, peak.right) >= (gate ?? -.infinity)
                let left = StreamGain.meterDB(peak.left, gainDB: loud ? gain : 0)
                let right = StreamGain.meterDB(peak.right, gainDB: loud ? gain : 0)
                let message = StreamWire.control(.levels, StreamWire.Levels(left: left.rounded(), right: right.rounded()))
                message.withUnsafeBytes { send($0, to: targets) }
            }
        }
    }

    private static func send(_ fd: Int32, _ bytes: UnsafeRawBufferPointer, to address: sockaddr_in) {
        UDP.send(fd, bytes, to: address, what: "the stream")
    }

    // MARK: Control (main thread)

    /// How this Mac reaches each listener, looked up again every 30 s (a cable plugged in or pulled).
    private var links: [UInt32: (link: StreamWire.Link?, at: Date)] = [:]

    @MainActor private func link(toward ip: in_addr) -> StreamWire.Link? {
        if let known = links[ip.s_addr], Date().timeIntervalSince(known.at) < 30 { return known.link }
        let link = NetworkLink.toward(ip)
        if links[ip.s_addr]?.link != link, links[ip.s_addr] != nil || link == .wifi {
            log.notice("Reaching \(UDP.string(ip)) over \(link?.rawValue ?? "an unknown link")")
        }
        links[ip.s_addr] = (link, Date())
        return link
    }

    @MainActor private func receiveControl() {
        guard let (data, sender) = UDP.receive(fd) else { return }
        let key = UDP.string(sender.sin_addr)
        let opened: Data? = data.withUnsafeBytes { bytes in
            guard let kind = StreamWire.kind(of: bytes) else { return nil }
            // Everything here is only for ThUNERs found over Bonjour (or this Mac).
            guard UDP.isLoopback(sender.sin_addr) || isKnownPeer?(sender.sin_addr) == true else {
                if Date().timeIntervalSince(lastIgnoredLog) > 10 {
                    lastIgnoredLog = Date()
                    log.notice("Ignoring stream messages from \(key): not a ThUNER found over Bonjour")
                }
                return nil
            }
            // The stream password: sealed with it, or (with none set) not sealed at all. Otherwise a subscriber is
            // told why, in the clear, and nothing else happens.
            let sealed = StreamCipher.isSealed(bytes)
            if let cipher {
                if sealed, let plain = cipher.open(bytes) { return plain }
                if kind == .subscribe { passwordProblem(.needed, to: sender) }
                return nil
            }
            if sealed {
                if kind == .subscribe { passwordProblem(.notSet, to: sender) }
                return nil
            }
            return data
        }
        guard let opened else { return }
        opened.withUnsafeBytes { bytes in
            guard let kind = StreamWire.kind(of: bytes) else { return }
            switch kind {
            case .subscribe:
                guard var request = StreamWire.controlBody(StreamWire.Subscribe.self, from: bytes) else { return }
                request.host = Self.displayable(request.host)
                let (packetizer, input, latency) = shared.withLock { ($0.packetizer, $0.source, $0.latencyFrames) }
                let live = sharing && packetizer != nil
                if live, listeners[key] != nil || listeners.count < Self.maxListeners {
                    if var listener = listeners[key] {
                        // The same Mac (its port changes if its ThUNER restarted).
                        let moved = UDP.string(listener.address) != UDP.string(sender)
                        listener.address = sender
                        listener.host = request.host
                        listener.method = request.method
                        listener.lastSeen = Date()
                        listeners[key] = listener
                        if moved { listenersChanged() }
                    } else {
                        log.notice("\(request.host) (\(key)) started listening (\(request.method.rawValue))")
                        listeners[key] = Listener(address: sender, host: request.host, method: request.method, lastSeen: Date())
                        listenersChanged()
                    }
                }
                let status = StreamWire.Status(host: host, sharing: live, source: live ? input : nil,
                                               sampleRate: packetizer.map { Double($0.sampleRate) },
                                               framesPerPacket: packetizer?.framesPerPacket,
                                               captureLatencyFrames: live ? latency : nil, echo: request.sentAt,
                                               idle: live ? idle : nil, link: link(toward: sender.sin_addr))
                reply(StreamWire.control(.status, status), to: sender)
            case .unsubscribe:
                if let gone = listeners.removeValue(forKey: key) {
                    log.notice("\(gone.host) stopped listening")
                    listenersChanged()
                }
            case .resend:
                // Only for someone already listening, each packet once, and no more than a lossy network needs.
                guard var listener = listeners[key], let request = StreamWire.controlBody(StreamWire.Resend.self, from: bytes) else { return }
                if Date().timeIntervalSince(listener.budgetSince) >= 1 {
                    listener.resendBudget = Listener.resendsPerSecond
                    listener.budgetSince = Date()
                }
                var seen = Set<UInt32>()
                let sequences = Array(request.sequences.prefix(64).filter { seen.insert($0).inserted }.prefix(listener.resendBudget))
                listener.resendBudget -= sequences.count
                listeners[key] = listener
                guard !sequences.isEmpty else { return }
                shared.withLock { $0.resends.append((listener.address, sequences)) }
                ready.signal()
            case .audio, .resentAudio, .status, .levels:
                break
            }
        }
    }

    @MainActor private func expireListeners() {
        if let packetizer = shared.withLock({ $0.packetizer }), !listeners.isEmpty,
           Date().timeIntervalSince(lastLog) >= 10 {
            lastLog = Date()
            log.notice("Sending: largest capture buffer \(packetizer.takeLargestAppend()) frames, \(packetizer.overflows) packets dropped, \(packetizer.discontinuities) input skips")
        }
        let stale = listeners.filter { Date().timeIntervalSince($0.value.lastSeen) > 4 }
        guard !stale.isEmpty else { return }
        for (key, listener) in stale {
            log.notice("Lost \(listener.host)")
            listeners[key] = nil
        }
        listenersChanged()
    }

    private func listenersChanged() {
        let targets = Array(listeners.values.map(\.address))
        shared.withLock { $0.targets = targets }
        onListenersChanged?(listeners.values.map(\.host).sorted())
    }
}

/// Listening to another ThUNER's stream: subscribes once a second, takes packets in on a network thread, and plays
/// them into a pair of an output device's channels with one of the playout methods.
final class AudioStreamReceiver: @unchecked Sendable {
    struct Settings: Equatable {
        var method: StreamMethod
        /// Raw: extra buffer beyond one output buffer. Resilient: the least extra buffer to keep.
        var marginMs: Double
        /// Resilient: how the buffer comes back down after a spike.
        var adapt = BufferAdapt.adaptive
        /// Nil for the system's default output.
        var outputUID: String?
        /// The chosen output's name, for saying which one isn't there.
        var outputName: String? = nil
        /// Zero-based first channel of the output pair.
        var outputChannel = 0
        /// Testing: throw away this share of first-time audio packets, as if the network lost them
        /// (`defaults write com.idallas.thuner streamDebugLossPercent 2`).
        var debugLoss = UserDefaults.standard.double(forKey: "streamDebugLossPercent") / 100
        var ioBufferFrames = 128
    }

    let settings: Settings
    let sourceHost: String
    /// What the sender said about itself. Main thread.
    private(set) var status: StreamWire.Status?
    /// Called on the main queue when `status` changes or playback fails.
    var onChange: (() -> Void)?
    private(set) var error: String?

    /// Where requests go: the source Mac's address it was found at, then whichever of its addresses it actually
    /// sends from. A Mac on Ethernet and Wi-Fi at once (same network) can be found at either, but sends from its
    /// primary connection, so following it keeps the stream off Wi-Fi when Ethernet is plugged in.
    private let target: Mutex<sockaddr_in>
    private var sourceAddress: sockaddr_in { target.withLock { $0 } }
    /// The address the source Mac sends from now.
    var sourceIP: in_addr { sourceAddress.sin_addr }
    /// All of the source Mac's addresses (set from the main thread, read on the network thread).
    private let sourceAddresses = Mutex(Set<UInt32>())

    func setSourceAddresses(_ addresses: [in_addr]) {
        sourceAddresses.withLock { $0 = Set(addresses.map(\.s_addr)) }
    }
    private var fd: Int32 = -1
    /// Packet arrivals, for comparing buffer settings afterwards
    /// (`defaults write com.idallas.thuner recordStreamTrace -bool YES`).
    private let trace = UserDefaults.standard.bool(forKey: "recordStreamTrace") ? StreamTraceRecorder() : nil
    private var source: DispatchSourceRead?
    private var subscribeTimer: Timer?
    private let packets = SPSCRing(slotSize: 8 + StreamWire.maxDatagram, capacity: 512)
    /// Created at the first packet (it needs the sample rate); then only touched on the render thread.
    private var playout: Playout?
    /// The stream rate the output was started for (0: no output), read on the network thread to spot a change
    /// or audio coming back after the output was released.
    private let engineRate = Atomic<UInt32>(0)
    /// When the last datagram from the sender arrived (a Double's bits).
    private let lastAudio = Atomic<UInt64>(0)
    /// Peak levels for meters: the sender's input as it measured it (the loudest since last read, and when it last
    /// said), and what this Mac played.
    private let sourceLevels = Mutex<(levels: (left: Double, right: Double), at: Double, fresh: Bool)?>(nil)
    private let received = PeakLevels()

    struct Levels {
        /// The sender's input since the last call; nil if it hasn't said anything new.
        var source: (left: Double, right: Double)?
        /// Whether the sender has said anything lately (it's gone, or an older ThUNER, if not).
        var sourceAlive: Bool
        /// What played here since the last call; nil if nothing did (the output's closed, or between buffers).
        var received: (left: Double, right: Double)?
    }

    /// Peaks since the last call, in dBFS.
    func takeLevels() -> Levels {
        let (source, alive) = sourceLevels.withLock { current -> ((left: Double, right: Double)?, Bool) in
            guard let latest = current else { return (nil, false) }
            let alive = HostClock.now() - latest.at < 1
            guard latest.fresh else { return (nil, alive) }
            current?.fresh = false
            return (latest.levels, alive)
        }
        return Levels(source: source, sourceAlive: alive, received: received.takeIfFresh())
    }

    /// Network thread only: which packets belong to the stream being played.
    private var gate = StreamGate()
    /// Resilient only: asking for lost packets again. Network thread only.
    private var resendTracker = ResendTracker()
    private let resendCounts = Mutex((requested: 0, recovered: 0, abandoned: 0))
    /// Lost packets asked for again, how many came back, and how many were given up on.
    var resendStats: (requested: Int, recovered: Int, abandoned: Int) { resendCounts.withLock { $0 } }

    /// Nothing has come for a couple of seconds (the sender's input went silent, or it stopped): close the output
    /// device rather than hold it open playing silence. The next packet opens it again.
    @MainActor private func releaseOutputIfQuiet() {
        guard output != nil, HostClock.now() - Double(bitPattern: lastAudio.load(ordering: .relaxed)) > 2 else { return }
        stopOutput()
        playout = nil
        engineRate.store(0, ordering: .relaxed)
        log.notice("Stream quiet; released the output")
        logAudioActivity()
        onChange?()
    }

    /// When opening the output last failed (unplugged, or it kept changing).
    private var outputFailedAt: Date?
    /// The failure last logged, so a retry that fails the same way doesn't log it again.
    private var loggedOutputFailure: String?

    /// The output couldn't be opened but audio is coming: try again every few seconds (the interface may be back).
    @MainActor private func retryOutputIfFailed() {
        guard output == nil, let failed = outputFailedAt, Date().timeIntervalSince(failed) >= 5,
              HostClock.now() - Double(bitPattern: lastAudio.load(ordering: .relaxed)) < 2 else { return }
        outputFailedAt = nil
        log.notice("Trying the stream output again")
        startOutput(sampleRate: streamRate)
    }

    /// Subscribed and the sender is sharing, but nothing's playing, so the output is closed. Main thread.
    @MainActor var isQuiet: Bool { fd >= 0 && output == nil && error == nil && status?.sharing == true }
    private let host = MacName.shown
    private let network = DispatchQueue(label: "com.idallas.thuner.stream-receive", qos: .userInteractive)
    private let log = ThunerLogger("stream")

    /// The stream password's cipher, if one is set (the sender has to have the same one).
    let cipher: StreamCipher?

    init(source: sockaddr_in, host: String, settings: Settings, cipher: StreamCipher?) {
        target = Mutex(source)
        sourceHost = host
        self.settings = settings
        self.cipher = cipher
    }

    /// Sends a control message to the sender, sealed if there's a password.
    private func send(_ message: Data, socket: Int32) {
        if let cipher {
            message.withUnsafeBytes { if let sealed = cipher.seal($0) { UDP.send(socket, sealed, to: sourceAddress) } }
        } else {
            UDP.send(socket, message, to: sourceAddress)
        }
    }

    var stats: PlayoutStats? { playout?.stats }

    @MainActor func start() {
        fd = UDP.socket(port: 0)
        guard fd >= 0 else {
            error = "Couldn't open a network socket"
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: network)
        let socket = fd
        source.setEventHandler { [weak self] in self?.receive(socket) }
        source.setCancelHandler { close(socket) }
        source.resume()
        self.source = source
        subscribe()
        subscribeTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.subscribe() }
        }
        log.notice("Listening to \(self.sourceHost) (\(self.settings.method.rawValue))")
    }

    @MainActor func stop() {
        subscribeTimer?.invalidate()
        subscribeTimer = nil
        if fd >= 0 { send(StreamWire.control(.unsubscribe, StreamWire.Subscribe(host: host, method: settings.method)), socket: fd) }
        source?.cancel()  // closes the socket once no handler is running
        source = nil
        stopOutput()
        fd = -1
    }

    @MainActor private func subscribe() {
        trace?.flush()
        releaseOutputIfQuiet()
        retryOutputIfFailed()
        send(StreamWire.control(.subscribe, StreamWire.Subscribe(host: host, method: settings.method, sentAt: HostClock.now())),
             socket: fd)
    }

    /// Recent round trips to the sender, in seconds (subscribe → status). Main thread.
    private var roundTrips: [Double] = []

    /// End-to-end latency, roughly, in ms: the sender's input, the network, the buffer, this Mac's output.
    struct Latency: Equatable {
        var captureMs: Double
        var networkMs: Double
        var bufferMs: Double
        var outputMs: Double
        /// The part of the playout's buffer level that's this Mac's output buffer (counted in `outputMs`).
        var outputBufferMs: Double
        var totalMs: Double { captureMs + networkMs + bufferMs + outputMs }
    }

    @MainActor var latency: Latency? {
        guard let stats = playout?.stats, stats.playing, let output, let status else { return nil }
        let streamRate = stats.sampleRate > 0 ? stats.sampleRate : 48_000
        let outputBufferMs = Double(output.ioBufferFrames) / output.sampleRate * 1000
        return Latency(
            captureMs: Double(status.captureLatencyFrames ?? 0) / streamRate * 1000,
            // Half the quickest recent round trip (the slower ones include the sender's main thread being busy).
            networkMs: (roundTrips.min() ?? 0) / 2 * 1000,
            // The buffer level counts the output buffer being filled; Output counts that already.
            bufferMs: max(stats.bufferedMs - outputBufferMs, 0),
            outputMs: Double(output.latencyFrames) / output.sampleRate * 1000,
            outputBufferMs: outputBufferMs)
    }

    // MARK: Network thread

    private func receive(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 2048)
        var sender = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        while true {
            let n = withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, MSG_DONTWAIT, $0, &length) }
            }
            // Nothing of ours is bigger than one Ethernet frame's worth; the queue's slots aren't either.
            guard n > 0 else { return }
            guard n <= StreamWire.maxDatagram else { continue }
            let arrival = HostClock.now()
            // Only the Mac we subscribed to, from any of its addresses (one with Wi-Fi and Ethernet may answer from
            // the other).
            let current = sourceAddress
            guard sender.sin_port == current.sin_port else { continue }
            if sender.sin_addr.s_addr != current.sin_addr.s_addr {
                guard sourceAddresses.withLock({ $0.contains(sender.sin_addr.s_addr) }) else { continue }
                // It answers from another of its addresses: its primary connection. Ask there from now on.
                target.withLock { $0.sin_addr = sender.sin_addr }
                let from = UDP.string(current.sin_addr), to = UDP.string(sender.sin_addr)
                log.notice("The stream's source sends from \(to), not \(from); following it")
            }
            func handle(_ bytes: UnsafeRawBufferPointer) {
                let n = bytes.count
                switch StreamWire.kind(of: bytes) {
                case .audio, .resentAudio:
                    // Only packets that belong to the stream being played (see StreamGate).
                    guard let header = StreamWire.audioHeader(bytes), gate.admit(header) else { return }
                    if settings.debugLoss > 0, !header.resent, Double.random(in: 0..<1) < settings.debugLoss { return }
                    lastAudio.store(arrival.bitPattern, ordering: .relaxed)
                    trace?.record(StreamTrace.Entry(arrival: arrival, header: header))
                    if settings.method == .resilient { trackLosses(header, at: arrival, socket: fd) }
                    if header.sampleRate != engineRate.load(ordering: .relaxed) {
                        engineRate.store(header.sampleRate, ordering: .relaxed)
                        let rate = Double(header.sampleRate)
                        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.startOutput(sampleRate: rate) } }
                    }
                    packets.push { slot in
                        slot.storeBytes(of: arrival, as: Double.self)
                        (slot + 8).copyMemory(from: bytes.baseAddress!, byteCount: n)
                        return 8 + n
                    }
                case .levels:
                    guard var levels = StreamWire.controlBody(StreamWire.Levels.self, from: bytes) else { return }
                    levels.left = levels.left.isFinite ? min(max(levels.left, -160), 20) : -160
                    levels.right = levels.right.isFinite ? min(max(levels.right, -160), 20) : -160
                    sourceLevels.withLock { current in
                        // Unread peaks still count: keep the loudest.
                        let previous = current?.fresh == true ? current?.levels : nil
                        current = ((max(levels.left, previous?.left ?? -160), max(levels.right, previous?.right ?? -160)), arrival, true)
                    }
                case .status:
                    var status = StreamWire.controlBody(StreamWire.Status.self, from: bytes)
                    let echo = status?.echo
                    status?.echo = nil
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if let echo, arrival - echo >= 0, arrival - echo < 1 {
                            self.roundTrips.append(arrival - echo)
                            if self.roundTrips.count > 10 { self.roundTrips.removeFirst() }
                            self.shareRoundTrip()
                        }
                        guard status != self.status else { return }
                        self.status = status
                        self.onChange?()
                    }
                default:
                    break
                }
            }
            // The stream password: with one set, only sealed datagrams (and a plain status, which can only say the
            // passwords don't match) count; with none, only plain ones.
            buffer.withUnsafeBytes { raw in
                let bytes = UnsafeRawBufferPointer(rebasing: raw[0..<n])
                if StreamCipher.isSealed(bytes) {
                    guard let cipher, let plain = cipher.open(bytes) else { return }
                    plain.withUnsafeBytes { handle($0) }
                } else if cipher == nil || StreamWire.kind(of: bytes) == .status {
                    handle(bytes)
                }
            }
        }
    }

    /// Resilient keeps room for resends to arrive in time, which takes the round trip.
    @MainActor private func shareRoundTrip() {
        guard let resilient = playout as? ResilientPlayout, let quickest = roundTrips.min() else { return }
        resilient.setResendRoundTrip(quickest)
    }

    /// Asks the sender again for packets that went missing (and, a few ms later, again if they still haven't come).
    private func trackLosses(_ header: AudioPacketHeader, at now: Double, socket: Int32) {
        let missing = resendTracker.received(header.sequence, resent: header.resent, at: now) + resendTracker.due(at: now)
        if !missing.isEmpty {
            send(StreamWire.control(.resend, StreamWire.Resend(sequences: missing)), socket: socket)
        }
        let t = resendTracker
        resendCounts.withLock { $0 = (t.requested, t.recovered, t.abandoned) }
    }

    // MARK: Output

    /// (Re)starts playback into the chosen output for a stream at `sampleRate`.
    @MainActor private func startOutput(sampleRate: Double) {
        stopOutput()
        guard fd >= 0 else { return }
        // No output is running, so nothing else is reading the queue: drop what piled up while there wasn't one.
        while packets.pop({ _ in }) {}
        streamRate = sampleRate
        let deviceID: AudioDeviceID?
        if let uid = settings.outputUID {
            deviceID = AudioDevices.outputDevice(uid: uid)?.id
            if deviceID == nil { error = "\(settings.outputName ?? "The output") isn't connected" }
        } else {
            deviceID = AudioDevices.defaultOutputDevice()
        }
        guard let deviceID, let outputRate = AudioDevices.nominalSampleRate(deviceID) else {
            if error == nil { error = "No output device" }
            outputFailedAt = Date()
            // Once per run of failures (the retry comes every few seconds).
            if error != loggedOutputFailure {
                loggedOutputFailure = error
                log.error("Couldn't start the stream output: \(self.error ?? "") (output \(self.settings.outputUID ?? "system default"))")
            }
            onChange?()
            return
        }

        let marginFrames = Int(settings.marginMs / 1000 * sampleRate)
        let rate = outputRate == sampleRate ? 0 : outputRate
        let playout: Playout = switch settings.method {
        case .raw: RawPlayout(targetFrames: marginFrames, outputRate: rate)
        case .resilient: ResilientPlayout(minimumFrames: marginFrames, outputRate: rate, adapt: settings.adapt,
                                          history: noteLearned())
        }
        let scratch = Scratch()
        let packets = self.packets
        let received = self.received
        do {
            let tap = try DeviceOutputTap(device: deviceID, firstChannel: settings.outputChannel,
                                          ioBufferFrames: settings.ioBufferFrames) { left, right, frames in
                let now = HostClock.now()
                while packets.pop({ slot in
                    let arrival = slot.loadUnaligned(as: Double.self)
                    let bytes = UnsafeRawBufferPointer(rebasing: slot[8...])
                    guard let header = StreamWire.audioHeader(bytes) else { return }
                    StreamWire.readSamples(bytes, header: header, into: scratch.samples)
                    playout.receive(header, samples: scratch.samples, arrival: arrival)
                }) {}
                playout.render(left: left, right: right, frames: frames, now: now)
                received.record(left: left, right: right, frames: frames)
            }
            try tap.start()
            output = tap
            self.playout = playout
            outputFailedAt = nil
            loggedOutputFailure = nil
            shareRoundTrip()
            error = nil
            watch(deviceID)
            logAudioActivity()
            log.notice("Stream output started: \(sampleRate) Hz stream to \(outputRate) Hz output, channel \(self.settings.outputChannel + 1), \(self.settings.method.rawValue), margin \(self.settings.marginMs) ms, I/O buffer \(tap.ioBufferFrames) frames")
        } catch {
            self.error = "Couldn't start the output: \(error.localizedDescription)"
            outputFailedAt = Date()
            log.error("Couldn't start the stream output: \(error.localizedDescription)")
        }
        onChange?()
    }

    /// Restarts the output when it changes under us: its sample rate, it going away, or (when following the
    /// system's choice) a different default output.
    @MainActor private func watch(_ device: AudioDeviceID) {
        let restart: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.output != nil else { return }
                self.recentRestarts = self.recentRestarts.filter { Date().timeIntervalSince($0) < 60 }
                guard self.recentRestarts.count < 10 else {
                    // Too many in a row: let it settle, then the retry in subscribe() picks it up.
                    self.stopOutput()
                    self.playout = nil
                    self.error = "The output keeps changing; trying again shortly"
                    self.outputFailedAt = Date()
                    self.onChange?()
                    return
                }
                self.recentRestarts.append(Date())
                self.log.notice("Stream output changed; restarting")
                self.startOutput(sampleRate: self.streamRate)
            }
        }
        var watched = [
            (device, kAudioDevicePropertyNominalSampleRate),
            (device, kAudioDevicePropertyDeviceIsAlive),
        ]
        if settings.outputUID == nil { watched.append((AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)) }
        for (object, selector) in watched {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            if AudioObjectAddPropertyListenerBlock(object, &address, .main, restart) == noErr {
                listeners.append((object, address, restart))
            }
        }
    }

    /// What macOS thinks ThUNER is doing with audio (recording drives the orange indicator), once it's caught up.
    @MainActor private func logAudioActivity() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [log] in
            guard let activity = AudioDevices.ownAudioActivity() else { return }
            log.notice("Core Audio says ThUNER is recording: \(activity.input), playing: \(activity.output)")
        }
    }

    /// What the resilient buffer learned about the network's spikes, kept while listening so the output closing
    /// between sides, or restarting, doesn't start it from nothing again. Starting to listen again starts it over.
    /// Only called once the output has stopped, so the old playout no longer touches it.
    private var learned: JitterHistory?

    @MainActor @discardableResult private func noteLearned() -> JitterHistory? {
        if output == nil, let resilient = playout as? ResilientPlayout, resilient.adapt != .quick { learned = resilient.learned }
        return learned
    }

    @MainActor private func stopOutput() {
        noteLearned()
        for (object, address, block) in listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, .main, block)
        }
        listeners.removeAll()
        output = nil
    }

    private var output: DeviceOutputTap?
    private var streamRate = 48_000.0
    private var recentRestarts: [Date] = []
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    /// Decoding space for the render thread, freed with the last output that uses it.
    private final class Scratch: @unchecked Sendable {
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: StreamWire.maxFramesPerPacket * StreamWire.channels)
        deinit { samples.deallocate() }
    }
}

/// The host clock (mach absolute time) in seconds: what Core Audio timestamps use.
enum HostClock {
    private static let factor: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1_000_000_000
    }()

    static func seconds(_ hostTime: UInt64) -> Double { Double(hostTime) * factor }
    static func now() -> Double { seconds(mach_absolute_time()) }
}

/// Bare UDP sockets, as `PeerLink` uses: IPv4 only (the other Macs are found over Bonjour as IPv4 addresses).
enum UDP {
    /// A UDP socket bound to `port` (0 for any), or -1.
    static func socket(port: UInt16) -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return -1 }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        // Room for bursts: a few hundred packets.
        var size: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        // Mark it as voice traffic, which Wi-Fi gives priority to.
        var tos: Int32 = 0xB8
        setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
        var service: Int32 = NET_SERVICE_TYPE_VO
        setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &service, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    static func send(_ fd: Int32, _ data: Data, to address: sockaddr_in) {
        guard fd >= 0 else { return }
        data.withUnsafeBytes { send(fd, $0, to: address, what: "a stream request") }
    }

    private static let failureLog = ThunerLogger("network")
    /// Since when sends to other Macs have failed with "No route to host" (a Double's bits; 0 = the last one went).
    private static let unreachableSince = Atomic<UInt64>(0)

    /// When sends to other Macs started failing with "No route to host", if the last one did. Heard from one of
    /// them since, that's macOS refusing ThUNER the local network rather than the other Mac being gone: after an app
    /// is installed or updated (Chrome updating itself, a build replacing ThUNER's bundle) macOS's Local Network
    /// check restarts, and a running ThUNER (seen with a build run from `build/`) can't reach the LAN again until
    /// it's relaunched.
    static var unreachableSinceDate: Date? {
        let bits = unreachableSince.load(ordering: .relaxed)
        return bits == 0 ? nil : Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits))
    }
    private static let lastFailure = Mutex<[String: Date]>([:])

    /// Sends one datagram; says so in the log when it fails, the first time and then at most every 10 minutes for
    /// the same address and error. Seen 2026-11-16: an app whose bundle was replaced on disk while it ran (a build
    /// over `build/Thuner.app`) had every new socket's sends refused with "No route to host" by macOS's Local
    /// Network check, while sockets opened earlier went on working; nothing showed it.
    @discardableResult
    static func send(_ fd: Int32, _ bytes: UnsafeRawBufferPointer, to address: sockaddr_in, what: String) -> Bool {
        var address = address
        let sent = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        let unicast = address.sin_addr.s_addr != INADDR_BROADCAST && !isLoopback(address.sin_addr)
        guard sent < 0 else {
            if unicast { unreachableSince.store(0, ordering: .relaxed) }
            return true
        }
        let code = errno
        if unicast, code == EHOSTUNREACH, unreachableSince.load(ordering: .relaxed) == 0 {
            unreachableSince.store(Date().timeIntervalSinceReferenceDate.bitPattern, ordering: .relaxed)
        }
        let to = string(address.sin_addr)
        let now = Date()
        let due = lastFailure.withLock { last in
            let key = "\(to)|\(code)"
            if let at = last[key], now.timeIntervalSince(at) < 600 { return false }
            last[key] = now
            return true
        }
        if due { failureLog.warning("Couldn't send \(what) to \(to): \(String(cString: strerror(code)))") }
        return false
    }

    static func receive(_ fd: Int32) -> (Data, sockaddr_in)? {
        var buffer = [UInt8](repeating: 0, count: 2048)
        var sender = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &sender) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &length) }
        }
        guard n > 0, sender.sin_family == sa_family_t(AF_INET) else { return nil }
        return (Data(buffer[0..<n]), sender)
    }

    static func address(_ ip: in_addr, port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = ip
        return addr
    }

    static var loopback: sockaddr_in { address(in_addr(s_addr: INADDR_LOOPBACK.bigEndian), port: StreamWire.port) }

    static func isLoopback(_ ip: in_addr) -> Bool { UInt32(bigEndian: ip.s_addr) >> 24 == 127 }

    static func string(_ ip: in_addr) -> String {
        var ip = ip
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        return inet_ntop(AF_INET, &ip, &buffer, socklen_t(INET_ADDRSTRLEN)).map { String(cString: $0) } ?? "?"
    }

    static func string(_ address: sockaddr_in) -> String {
        var ip = address.sin_addr
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        let text = inet_ntop(AF_INET, &ip, &buffer, socklen_t(INET_ADDRSTRLEN)).map { String(cString: $0) } ?? "?"
        return "\(text):\(UInt16(bigEndian: address.sin_port))"
    }
}

/// Writes stream packet arrivals to `~/Library/Caches/Thuner/stream-traces/<date>.csv` (see `StreamTrace`).
/// Recorded on the network thread, written out once a second from the main thread.
final class StreamTraceRecorder: Sendable {
    private let pending = Mutex<[StreamTrace.Entry]>([])
    private let file: Mutex<FileHandle?>
    let url: URL

    init() {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Thuner/stream-traces", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate, .withTime])
        url = folder.appendingPathComponent("\(stamp).csv")
        FileManager.default.createFile(atPath: url.path, contents: Data((StreamTrace.columns + "\n").utf8))
        file = Mutex(try? FileHandle(forWritingTo: url))
        _ = try? file.withLock { try $0?.seekToEnd() }
        ThunerLogger("stream").notice("Recording the stream's packet arrivals to \(self.url.path)")
    }

    func record(_ entry: StreamTrace.Entry) { pending.withLock { $0.append(entry) } }

    func flush() {
        let entries = pending.withLock { list -> [StreamTrace.Entry] in defer { list.removeAll(keepingCapacity: true) }; return list }
        guard !entries.isEmpty else { return }
        let text = entries.map(StreamTrace.line).joined(separator: "\n") + "\n"
        file.withLock { try? $0?.write(contentsOf: Data(text.utf8)) }
    }
}
