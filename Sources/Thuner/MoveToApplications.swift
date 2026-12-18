import AppKit
import Darwin
import ThunerCore

/// At launch, before anything starts: opened from Downloads (macOS's temporary copy), a disk image or another
/// folder, offer to move ThUNER to Applications and carry on from there. Like LetsMove.
@MainActor
enum MoveToApplications {
    static let declinedKey = "moveToApplicationsDeclined"
    /// `-moveToApplicationsTest <folder>`: ask whatever the build and place, and move into that folder instead
    /// (for checking the move with the demo copy, without touching /Applications).
    private static let testArgument = "moveToApplicationsTest"
    /// Passed to the moved copy: the disk image it was opened from, to eject.
    private static let ejectArgument = "ejectAfterMove"

    /// True when ThUNER is moving and relaunching: the caller stops launching.
    static func offerIfNeeded() -> Bool {
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if let volume = arguments[ejectArgument] as? String { eject(volume) }
        let testFolder = arguments[testArgument] as? String
        let bundlePath = Bundle.main.bundlePath
        let place = AppLocation.place(of: bundlePath, home: NSHomeDirectory())
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let defaults = UserDefaults.standard
        guard testFolder != nil
            || AppLocation.shouldOffer(place, isDevelopmentBuild: version.hasSuffix("-dev"),
                                       isReleaseBundleID: Bundle.main.bundleIdentifier == "com.idallas.thuner",
                                       declined: defaults.bool(forKey: declinedKey)) else { return false }

        let alert = NSAlert()
        alert.messageText = "Move ThUNER to your Applications folder?"
        switch place {
        case .translocated:
            alert.informativeText = "ThUNER is running from where it was downloaded, so macOS runs it from a temporary copy: it can't update itself there, and it stops if the download is moved or deleted."
        case .otherVolume:
            alert.informativeText = "ThUNER is running from the disk image, so it stops when the disk image is ejected and can't update itself."
        default:
            alert.informativeText = "ThUNER works best from Applications, where it can update itself."
        }
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: place == .elsewhere ? "Not Now" : "Keep Running from Here")
        if place == .elsewhere {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don't ask again"
        }
        NSApp.activate()
        let answer = alert.runModal()
        if alert.suppressionButton?.state == .on { defaults.set(true, forKey: declinedKey) }
        guard answer == .alertFirstButtonReturn else { return false }

        do {
            try move(from: place, to: testFolder.map { URL(fileURLWithPath: $0, isDirectory: true) })
            return true
        } catch {
            let failed = NSAlert(error: error)
            failed.messageText = "ThUNER couldn't move itself to Applications"
            failed.informativeText = "\(error.localizedDescription)\n\nYou can drag ThUNER to Applications in the Finder instead. It carries on from here for now."
            failed.runModal()
            return false
        }
    }

    private static func move(from place: AppLocation.Place, to testFolder: URL?) throws {
        let fm = FileManager.default
        let running = Bundle.main.bundleURL
        // Where the files really are: a translocated copy's original (to put in the Trash afterwards).
        let original = place == .translocated ? (originalURL(ofTranslocated: running) ?? running) : running
        let folder = try testFolder ?? applicationsFolder()
        let destination = folder.appendingPathComponent("ThUNER.app")

        // An older copy there goes to the Trash (quitting it first if it's running).
        if fm.fileExists(atPath: destination.path) {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            where app != NSRunningApplication.current && app.bundleURL?.standardizedFileURL == destination.standardizedFileURL {
                app.terminate()
                let deadline = Date().addingTimeInterval(5)
                while !app.isTerminated, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            }
            try fm.trashItem(at: destination, resultingItemURL: nil)
        }
        // Copy from what's running: a translocated copy is the same files, read-only.
        try fm.copyItem(at: running, to: destination)
        // Without this, macOS would run the moved copy from another temporary location too.
        removeQuarantine(destination)
        ThunerLogger("general").notice("Moved ThUNER from \(original.path) to \(destination.path)")

        var arguments = Array(CommandLine.arguments.dropFirst())
        if let index = arguments.firstIndex(of: "-\(testArgument)") {
            arguments.removeSubrange(index..<min(index + 2, arguments.count))
        }
        if place == .otherVolume, let volume = AppLocation.volume(of: running.path) {
            arguments += ["-\(ejectArgument)", volume]
        } else if original != destination {
            try? fm.trashItem(at: original, resultingItemURL: nil)
        }
        relaunch(destination, arguments: arguments)
    }

    /// /Applications if this user can write to it (an administrator), else their own ~/Applications.
    private static func applicationsFolder() throws -> URL {
        let shared = URL(fileURLWithPath: "/Applications", isDirectory: true)
        if FileManager.default.isWritableFile(atPath: shared.path) { return shared }
        let own = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Applications")
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        return own
    }

    /// Security's `SecTranslocateCreateOriginalPathForURL`, looked up at run time (it isn't in the public headers).
    private static func originalURL(ofTranslocated url: URL) -> URL? {
        typealias Original = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let symbol = dlsym(handle, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        let function = unsafeBitCast(symbol, to: Original.self)
        return function(url as CFURL, nil)?.takeRetainedValue() as URL?
    }

    private static func removeQuarantine(_ url: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        process.arguments = ["-d", "-r", "com.apple.quarantine", url.path]
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    /// Opens the moved copy once this one has quit (as `AppModel.relaunch` does).
    private static func relaunch(_ app: URL, arguments: [String]) {
        let script = "while /bin/kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open -n \"$0\" --args \"$@\""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, app.path] + arguments
        try? process.run()
        NSApp.terminate(nil)
    }

    /// The moved copy ejects the disk image it was opened from, a moment after launch: only a mounted disk image,
    /// never a drive.
    private static func eject(_ volume: String) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            guard isDiskImage(volume) else { return }
            _ = run("/usr/bin/hdiutil", ["detach", volume])
        }
    }

    nonisolated private static func isDiskImage(_ volume: String) -> Bool {
        guard let data = run("/usr/bin/hdiutil", ["info", "-plist"]),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return false }
        return images.contains { image in
            (image["system-entities"] as? [[String: Any]] ?? []).contains { $0["mount-point"] as? String == volume }
        }
    }

    nonisolated private static func run(_ tool: String, _ arguments: [String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}
