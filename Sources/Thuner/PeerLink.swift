import Darwin
import Foundation
import ThunerCore
import os

/// Tiny LAN coordination channel between the ThUNER instances: JSON over UDP.
///
/// Each instance advertises itself over Bonjour (`_thuner._udp`) and sends its messages directly to every
/// other instance it has found. UDP broadcast goes out too, as a fallback, but macOS silently drops an app's
/// broadcasts in some setups (seen on a Mac mini: sendto succeeded, nothing arrived) while unicast gets through.
final class PeerLink: NSObject, @unchecked Sendable {
    struct Message: Codable {
        enum Event: String, Codable {
            /// Just pushed cover art.
            case push
            /// Heartbeat: hearing audio (identifying) or playing something.
            case active
            /// Went quiet: the other Mac can take over right away.
            case idle
            /// A play came due for scrobbling: `nowPlaying` with `startedAt`, and where it went (`scrobbledTo`).
            /// The other Mac sends it to its own services that aren't on the list. ThUNERs from before this case
            /// can't decode the message and ignore it.
            case scrobbled
        }

        var v = 1
        /// Unique per message, so a copy that arrives twice (unicast and broadcast) is handled once.
        var id: String? = UUID().uuidString
        var instance: String
        var host: String
        /// "primary" for a Mac that defers to no one, else "secondary": what ThUNERs before "Defer to" go by.
        var role: String
        /// Who the sender defers to (nil: no one), so two Macs deferring to each other can tell.
        var defersTo: String?
        var event: Event
        /// "Artist – Title", for logs.
        var track: String?
        /// What's playing there, with artwork, so the other Mac can show it.
        var nowPlaying: Track?
        /// For `scrobbled`: when the play started.
        var startedAt: Date?
        /// For `scrobbled`: the services that have the play (sent, queued or already there), as
        /// `ScrobbleDestination`s.
        var scrobbledTo: [String]?
        /// For `scrobbled`: scrobbling is paused there, so the play shouldn't be scrobbled anywhere.
        var scrobblingPaused: Bool?
    }

    static let port: UInt16 = 47_474

    /// Called on the main queue for messages from other instances.
    var onMessage: ((Message) -> Void)?
    /// Called on the main queue when other ThUNERs appear or disappear, with their host names.
    var onPeersChanged: (([String]) -> Void)?
    /// A ThUNER's addresses changed (a Mac that joined Wi-Fi as well as Ethernet, say).
    var onAddressesChanged: (() -> Void)?
    private var peerHosts: [String: String] = [:]

    private let instance = UUID().uuidString
    private let host = MacName.shown
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private let log = ThunerLogger("peers")

    // Bonjour: our own advertisement, the browser, and the IPv4 addresses of the other instances by service name.
    private var advertisement: NetService?
    private let browser = NetServiceBrowser()
    private var resolving: [NetService] = []
    /// Every ThUNER service found, to look up again when a Mac's addresses change.
    private var services: [String: NetService] = [:]
    private var lastRefresh = Date.distantPast
    /// When a message from another ThUNER last arrived.
    private(set) var lastHeard = Date.distantPast
    private var peers: [String: [sockaddr_in]] = [:]
    /// When each of a ThUNER's addresses was last reported by a lookup, by service name. A lookup can come back
    /// with only one of a Mac's two (Ethernet and Wi-Fi on the same network) even though Bonjour knows both, so
    /// an address is kept until it's gone unreported for `addressKeptFor`, not dropped at the next lookup.
    private var addressSeen: [String: [UInt32: Date]] = [:]
    static let addressKeptFor: TimeInterval = 60 * 60
    private var lastIgnoredLog = Date.distantPast
    /// Lookups tried so far per service, while it's still around (cleared when it goes).
    private var resolveAttempts: [String: Int] = [:]
    /// Ids of recently handled messages.
    private var recentMessageIDs: [String] = []

    func start() {
        guard fd < 0 else { return }
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            log.error("socket() failed: \(errno)")
            return
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else {
            log.error("bind() failed: \(errno)")
            close(fd)
            fd = -1
            return
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in self?.receive() }
        source.resume()
        self.source = source
        log.notice("Listening for other ThUNERs on UDP \(Self.port)")

        let advertisement = NetService(domain: "local.", type: "_thuner._udp.", name: instance, port: Int32(Self.port))
        advertisement.publish()
        self.advertisement = advertisement
        browser.delegate = self
        browser.searchForServices(ofType: "_thuner._udp.", inDomain: "local.")
    }

    func send(_ event: Message.Event, defersTo: String?, nowPlaying: Track?) {
        deliver(Message(instance: instance, host: host, role: Self.role(defersTo), defersTo: defersTo, event: event,
                        track: nowPlaying?.displayName, nowPlaying: nowPlaying))
    }

    /// Tells the other ThUNERs a play came due for scrobbling and which services have it.
    func sendScrobbled(_ track: Track, startedAt: Date, to destinations: [String], paused: Bool, defersTo: String?) {
        deliver(Message(instance: instance, host: host, role: Self.role(defersTo), defersTo: defersTo, event: .scrobbled,
                        track: track.displayName, nowPlaying: track, startedAt: startedAt, scrobbledTo: destinations,
                        scrobblingPaused: paused))
    }

    private static func role(_ defersTo: String?) -> String { defersTo == nil ? "primary" : "secondary" }

    private func deliver(_ message: Message) {
        guard fd >= 0 else { return }
        let event = message.event
        let nowPlaying = message.nowPlaying
        guard let data = try? JSONEncoder().encode(message) else { return }
        var broadcast = sockaddr_in()
        broadcast.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        broadcast.sin_family = sa_family_t(AF_INET)
        broadcast.sin_port = Self.port.bigEndian
        broadcast.sin_addr.s_addr = INADDR_BROADCAST

        // One address per peer is enough; a Mac with Wi-Fi and Ethernet on the same network has two.
        let targets = peers.values.compactMap(\.first) + [broadcast]
        for addr in targets {
            data.withUnsafeBytes { UDP.send(fd, $0, to: addr, what: event.rawValue) }
        }
        log.notice("Sent \(event.rawValue) to \(self.peers.count) ThUNER(s) plus broadcast (\(nowPlaying?.displayName ?? ""))")
    }

    fileprivate func found(_ service: NetService) {
        guard service.name != instance else { return }
        services[service.name] = service
        resolveAttempts[service.name] = 0
        resolve(service)
    }

    private func resolve(_ service: NetService) {
        if !resolving.contains(where: { $0 === service }) { resolving.append(service) }
        service.delegate = self
        service.resolve(withTimeout: 10)
    }

    /// Looking an address up can fail, or come back without an IPv4 one, when both Macs start at once (after a
    /// power cut, say). Without trying again, the two ignore each other until one restarts.
    fileprivate func resolveAgain(_ service: NetService) {
        let attempts = (resolveAttempts[service.name] ?? 0) + 1
        guard attempts <= 6, peers[service.name] == nil else { return }
        resolveAttempts[service.name] = attempts
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            // Unless it went away meanwhile.
            guard let self, self.resolveAttempts[service.name] != nil, self.peers[service.name] == nil else { return }
            service.stop()
            self.resolve(service)
        }
    }

    fileprivate func resolved(_ service: NetService) {
        resolving.removeAll { $0 === service }
        let reported: [sockaddr_in] = (service.addresses ?? []).compactMap { data in
            data.withUnsafeBytes { raw -> sockaddr_in? in
                guard raw.count >= MemoryLayout<sockaddr_in>.size,
                      raw.load(as: sockaddr.self).sa_family == sa_family_t(AF_INET) else { return nil }
                var addr = raw.load(as: sockaddr_in.self)
                addr.sin_port = Self.port.bigEndian
                return addr
            }
        }
        guard !reported.isEmpty else {
            resolveAgain(service)
            return
        }
        merge(reported, into: service)
        // NetService can report only the first of a Mac's addresses; the system's own lookup of its name gives
        // every one Bonjour has (Ethernet and Wi-Fi), so ask that too, off the main thread.
        if let hostName = service.hostName {
            let name = service.name
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let all = Self.lookUp(hostName)
                DispatchQueue.main.async {
                    guard let self, let service = self.services[name], !all.isEmpty else { return }
                    self.merge(all, into: service)
                }
            }
        }
    }

    /// Every IPv4 address the system has for a .local name, on the ThUNER port. Blocking.
    nonisolated static func lookUp(_ hostName: String) -> [sockaddr_in] {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostName, nil, &hints, &list) == 0 else { return [] }
        defer { freeaddrinfo(list) }
        var found: [sockaddr_in] = []
        var next = list
        while let entry = next {
            if let addr = entry.pointee.ai_addr, addr.pointee.sa_family == sa_family_t(AF_INET) {
                var address = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                address.sin_port = port.bigEndian
                if !UDP.isLoopback(address.sin_addr), !found.contains(where: { $0.sin_addr.s_addr == address.sin_addr.s_addr }) {
                    found.append(address)
                }
            }
            next = entry.pointee.ai_next
        }
        return found
    }

    /// Adds a lookup's addresses to what's known for a ThUNER (see `addressSeen`).
    private func merge(_ reported: [sockaddr_in], into service: NetService) {
        // This lookup's addresses, plus earlier ones reported within the last hour (see `addressSeen`); the
        // known order kept, new ones after.
        let now = Date()
        var seen = addressSeen[service.name] ?? [:]
        for address in reported { seen[address.sin_addr.s_addr] = now }
        seen = seen.filter { now.timeIntervalSince($0.value) < Self.addressKeptFor }
        addressSeen[service.name] = seen
        let earlier = (peers[service.name] ?? []).filter { seen[$0.sin_addr.s_addr] != nil }
        let addresses = earlier + reported.filter { new in !earlier.contains { $0.sin_addr.s_addr == new.sin_addr.s_addr } }
        if peers[service.name] == nil {
            log.notice("Found another ThUNER at \(service.hostName ?? "?")")
        } else if Set(peers[service.name]!.map(\.sin_addr.s_addr)) != Set(addresses.map(\.sin_addr.s_addr)) {
            log.notice("\(service.hostName ?? "?") is now at \(addresses.map { Self.string($0.sin_addr) }.joined(separator: ", "))")
            peers[service.name] = addresses
            onAddressesChanged?()
        } else {
            // Same addresses: keep the order (the one it's heard from first).
            return
        }
        peers[service.name] = addresses
        peerHosts[service.name] = (service.hostName ?? service.name).replacingOccurrences(of: ".local.", with: "")
        onPeersChanged?(Array(peerHosts.values).sorted())
    }

    fileprivate func removed(_ service: NetService) {
        resolving.removeAll { $0 === service }
        resolveAttempts[service.name] = nil
        services[service.name] = nil
        peers[service.name] = nil
        addressSeen[service.name] = nil
        peerHosts[service.name] = nil
        onPeersChanged?(Array(peerHosts.values).sorted())
    }

    /// Messages are only taken from ThUNERs found over Bonjour: anything on the network can send a datagram to
    /// this port, and a made-up "the turntable Mac is playing" would silence this Mac's mic and put whatever
    /// it liked on the display. (Bonjour can be spoofed too, but it takes more than one packet.)
    private func receive() {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var sender = sockaddr_in()
        var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &sender) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &senderLength) }
        }
        guard n > 0 else { return }
        guard sender.sin_family == sa_family_t(AF_INET), isKnownPeer(sender.sin_addr) else {
            // Our own broadcast, heard back from this Mac's other address (Ethernet and Wi-Fi both up).
            if Self.isOwnAddress(sender.sin_addr) { return }
            // One line per 10 s: anything on the LAN can send these, and each line goes in the activity log.
            if Date().timeIntervalSince(lastIgnoredLog) > 10 {
                lastIgnoredLog = Date()
                log.notice("Ignoring messages from \(Self.string(sender.sin_addr)): not a ThUNER found over Bonjour")
            }
            refreshAddresses()
            return
        }
        guard let message = try? JSONDecoder().decode(Message.self, from: Data(buffer[0..<n])),
              message.instance != instance else { return }
        preferAddress(sender.sin_addr)
        if let id = message.id {
            guard !recentMessageIDs.contains(id) else { return }
            recentMessageIDs.append(id)
            if recentMessageIDs.count > 64 { recentMessageIDs.removeFirst(recentMessageIDs.count - 64) }
        }
        log.notice("Heard \(message.event.rawValue) from \(message.host) (\(message.role))")
        lastHeard = Date()
        onMessage?(message)
    }
}

extension PeerLink {
    func isKnownPeer(_ address: in_addr) -> Bool {
        peers.values.contains { $0.contains { $0.sin_addr.s_addr == address.s_addr } }
    }

    /// Whether `address` belongs to one of this Mac's own network interfaces.
    static func isOwnAddress(_ address: in_addr) -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return false }
        defer { freeifaddrs(list) }
        var next = list
        while let entry = next {
            if let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) {
                let own = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                if own == address.s_addr { return true }
            }
            next = entry.pointee.ifa_next
        }
        return false
    }

    /// Looks every ThUNER up again, at most every 30 seconds: a message from an address we don't know may be a
    /// known Mac that has a new one (it joined Wi-Fi as well as Ethernet, or got a new lease). Bonjour stays the
    /// only way in; this just asks it again.
    func refreshAddresses() {
        guard Date().timeIntervalSince(lastRefresh) >= 30, !services.isEmpty else { return }
        lastRefresh = Date()
        for service in services.values where !resolving.contains(where: { $0 === service }) {
            service.stop()
            resolve(service)
        }
    }

    /// A Mac with Ethernet and Wi-Fi on the same network has two addresses; it sends from its primary one, so the
    /// one it was last heard from goes first (where messages and the stream go).
    func preferAddress(_ address: in_addr) {
        for (name, list) in peers {
            guard let i = list.firstIndex(where: { $0.sin_addr.s_addr == address.s_addr }), i > 0 else { continue }
            var reordered = list
            reordered.insert(reordered.remove(at: i), at: 0)
            peers[name] = reordered
        }
    }

    /// Every IPv4 address of the ThUNER on `host`.
    func addresses(ofHost host: String) -> [in_addr] {
        guard let name = peerHosts.first(where: { $0.value == host })?.key else { return [] }
        return peers[name]?.map(\.sin_addr) ?? []
    }

    /// The IPv4 address of the ThUNER on `host` (a name as passed to `onPeersChanged`), if it's been found.
    func address(ofHost host: String) -> in_addr? {
        guard let name = peerHosts.first(where: { $0.value == host })?.key else { return nil }
        return peers[name]?.first?.sin_addr
    }

    private static func string(_ address: in_addr) -> String {
        var addr = address
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        return inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)).map { String(cString: $0) } ?? "?"
    }
}

extension PeerLink: NetServiceBrowserDelegate, NetServiceDelegate {
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        found(service)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        removed(service)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        resolved(sender)
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolving.removeAll { $0 === sender }
        log.notice("Couldn't look up another ThUNER yet (\(errorDict.description)); trying again")
        resolveAgain(sender)
    }
}
