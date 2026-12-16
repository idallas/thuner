import SystemConfiguration

/// This Mac's names, read from the system's own settings: never from the network.
///
/// `ProcessInfo.hostName` (and `Host.current()`'s names) can resolve the name over DNS, and on a first run that
/// waits on macOS's Local Network question: ThUNER froze at launch until it was answered.
enum MacName {
    /// The computer name from Sharing settings ("Dallas's Mac mini"): what ThUNERs call each other.
    static let computer: String? = SCDynamicStoreCopyComputerName(nil, nil) as String?
    /// The Bonjour name, without ".local" ("echo" for echo.local).
    static let local: String? = SCDynamicStoreCopyLocalHostName(nil) as String?
    /// The name to announce: the computer name, else the Bonjour name.
    static var shown: String { computer ?? local ?? "Mac" }
}
