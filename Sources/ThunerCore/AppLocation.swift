import Foundation

/// Where ThUNER's bundle is running from, and whether to offer to move it to Applications. Opened from Downloads,
/// macOS runs a read-only temporary copy (App Translocation) that Sparkle can't update and that dies if the download
/// is moved or deleted; opened from the disk image, it's gone when the image is ejected.
public enum AppLocation {
    public enum Place: Equatable, Sendable {
        /// /Applications or ~/Applications, or a folder inside one.
        case applications
        /// macOS's temporary copy of an app opened where it was downloaded.
        case translocated
        /// Straight from a mounted disk image (or any other volume).
        case otherVolume
        /// The repo's build output (`build/Thuner.app`): never asked.
        case buildFolder
        /// Anywhere else: Downloads, the Desktop, a folder of the user's.
        case elsewhere
    }

    public static func place(of bundlePath: String, home: String) -> Place {
        let path = (bundlePath as NSString).standardizingPath
        if path.contains("/AppTranslocation/") { return .translocated }
        let parent = (path as NSString).deletingLastPathComponent
        for apps in ["/Applications", (home as NSString).appendingPathComponent("Applications")]
        where parent == apps || parent.hasPrefix(apps + "/") {
            return .applications
        }
        if (parent as NSString).lastPathComponent == "build" { return .buildFolder }
        if path.hasPrefix("/Volumes/") { return .otherVolume }
        return .elsewhere
    }

    /// Whether to ask at launch. Development builds and other bundle IDs (the demo copy) are never asked. "Don't ask
    /// again" covers a copy kept somewhere of the user's choosing, but not the two places it can't keep working from.
    public static func shouldOffer(_ place: Place, isDevelopmentBuild: Bool, isReleaseBundleID: Bool,
                                   declined: Bool) -> Bool {
        guard !isDevelopmentBuild, isReleaseBundleID else { return false }
        switch place {
        case .applications, .buildFolder: return false
        case .translocated, .otherVolume: return true
        case .elsewhere: return !declined
        }
    }

    /// The folder of the disk image the app was opened from, to eject once it's been copied off: `/Volumes/Name`.
    public static func volume(of bundlePath: String) -> String? {
        let parts = (bundlePath as NSString).standardizingPath.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 3, parts[0] == "Volumes" else { return nil }
        return "/Volumes/\(parts[1])"
    }
}
