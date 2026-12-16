import CoreWLAN
import Darwin
import Foundation
import ThunerCore

/// Whether this Mac reaches another one over Wi-Fi or a wired connection: the local address a packet to it would
/// leave from (a connected UDP socket sends nothing), and the interface that address belongs to. No permissions
/// needed. Streaming over Wi-Fi needs a bigger buffer (AWDL takes the radio off the network for ~90 ms every half
/// second, and stalls of a few hundred ms are common), so the Stream window says so.
enum NetworkLink {
    /// Nil for this Mac itself, or if it can't be told.
    static func toward(_ ip: in_addr) -> StreamWire.Link? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = in_port_t(9).bigEndian
        remote.sin_addr = ip
        let connected = withUnsafePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return nil }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0, !UDP.isLoopback(local.sin_addr), let name = interfaceName(for: local.sin_addr) else { return nil }
        return wifiInterfaces.contains(name) ? .wifi : .wired
    }

    private static func interfaceName(for ip: in_addr) -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let found = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if found == ip.s_addr { return String(cString: entry.pointee.ifa_name) }
        }
        return nil
    }

    /// The Mac's Wi-Fi interfaces (`en0` on a laptop, `en1` on a Mac mini).
    private static var wifiInterfaces: Set<String> { Set(CWWiFiClient.shared().interfaceNames() ?? []) }
}
