import AppKit
import ThunerCore

/// Demo mode, for screenshots: `Scripts/demo.sh` makes a copy of the app with its own bundle ID (so its settings
/// are its own) and opens it with `-demo YES`. It keeps its data in its own folder and its own Keychain items, never
/// listens, never touches the network, a Tuneshine or a scrobbling service, and starts with a made-up record
/// playing and a made-up history (`AppModel.stageDemo`).
enum Demo {
    static let isOn: Bool = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["demo"] != nil

    /// The real app's bundle ID: demo mode refuses to run under it, or it would read and change the real settings.
    static let realBundleID = "com.idallas.thuner"

    /// The folder under Application Support and Caches.
    static let folderName = isOn ? "Thuner Demo" : "Thuner"

    /// The Keychain service, so a demo copy never sees the real Last.fm session or stream password.
    static let keychainService = isOn ? "com.idallas.thuner.demo" : "com.idallas.thuner"

    /// Whether this copy may run in demo mode.
    static var isSafe: Bool { Bundle.main.bundleIdentifier != realBundleID }

    struct Album {
        let title: String
        let artist: String
        let tracks: [String]
        let colors: (NSColor, NSColor)
        let ink: NSColor
        let motif: Motif
    }

    enum Motif { case sun, rings, grid, bars, dot }

    static let playing = Album(title: "Low Tide Signals", artist: "The Marlow Quartet",
                               tracks: ["Harbour Lights", "Breakwater", "Night Ferry"],
                               colors: (rgb(0xF3D9A4), rgb(0x7A3D5C)), ink: rgb(0x2C2340), motif: .sun)

    static let albums: [Album] = [
        playing,
        Album(title: "Paper Satellites", artist: "Juniper Hale", tracks: ["Orbit Song", "Static Bloom"],
              colors: (rgb(0x1F3B73), rgb(0x0B1630)), ink: rgb(0xF2E9D8), motif: .rings),
        Album(title: "Night Bus Home", artist: "Okafor & the Lanterns", tracks: ["Last Stop", "Sodium Light"],
              colors: (rgb(0xFFB547), rgb(0xE2532D)), ink: rgb(0x1E1A17), motif: .bars),
        Album(title: "Fieldwork", artist: "Ada Varga", tracks: ["Grass Under Snow"],
              colors: (rgb(0xDDE6D5), rgb(0x8FA987)), ink: rgb(0x23301F), motif: .grid),
        Album(title: "Copper Coast", artist: "The Fenwicks", tracks: ["Undertow", "Salt Road"],
              colors: (rgb(0x2E6E68), rgb(0x123331)), ink: rgb(0xF5C99B), motif: .dot),
    ]

    private static func rgb(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    /// The album's cover, drawn and saved with ThUNER's own covers; a file URL.
    @MainActor private static var covers: [String: URL] = [:]

    @MainActor static func cover(_ album: Album) -> URL? {
        if let url = covers[album.title] { return url }
        let size = NSSize(width: 600, height: 600)
        let image = NSImage(size: size, flipped: false) { rect in
            NSGradient(starting: album.colors.0, ending: album.colors.1)?.draw(in: rect, angle: -90)
            album.ink.withAlphaComponent(0.85).setFill()
            album.ink.withAlphaComponent(0.85).setStroke()
            switch album.motif {
            case .sun:
                NSColor(srgbRed: 1, green: 0.86, blue: 0.55, alpha: 1).setFill()
                NSBezierPath(ovalIn: NSRect(x: 170, y: 160, width: 260, height: 260)).fill()
                album.ink.setFill()
                NSBezierPath(rect: NSRect(x: 0, y: 0, width: 600, height: 290)).fill()
                for (i, y) in [250, 205, 160, 110, 55].enumerated() {
                    album.colors.1.withAlphaComponent(0.7).setFill()
                    NSBezierPath(rect: NSRect(x: 0, y: y, width: 600, height: 8 + i * 4)).fill()
                }
            case .rings:
                for r in stride(from: 60, through: 260, by: 40) {
                    let path = NSBezierPath(ovalIn: NSRect(x: 300 - r, y: 230 - r, width: r * 2, height: r * 2))
                    path.lineWidth = 3
                    path.stroke()
                }
                NSBezierPath(ovalIn: NSRect(x: 395, y: 330, width: 34, height: 34)).fill()
            case .bars:
                for i in 0..<9 {
                    let h = [120, 220, 170, 300, 250, 190, 280, 140, 210][i]
                    NSBezierPath(roundedRect: NSRect(x: 60 + i * 56, y: 60, width: 34, height: h), xRadius: 6, yRadius: 6).fill()
                }
            case .grid:
                for x in 0..<8 { for y in 0..<5 where (x + y) % 3 != 0 {
                    NSBezierPath(ovalIn: NSRect(x: 70 + x * 62, y: 60 + y * 62, width: 22, height: 22)).fill()
                } }
            case .dot:
                NSBezierPath(ovalIn: NSRect(x: 140, y: 80, width: 320, height: 320)).fill()
                album.colors.0.setFill()
                NSBezierPath(rect: NSRect(x: 0, y: 200, width: 600, height: 14)).fill()
            }
            let title = NSAttributedString(string: album.title, attributes: [
                .font: NSFont.systemFont(ofSize: 54, weight: .heavy),
                .foregroundColor: album.motif == .sun ? album.ink : album.ink,
            ])
            title.draw(with: NSRect(x: 44, y: 470, width: 520, height: 90), options: [.usesLineFragmentOrigin])
            let artist = NSAttributedString(string: album.artist.uppercased(), attributes: [
                .font: NSFont.systemFont(ofSize: 20, weight: .semibold),
                .foregroundColor: album.ink.withAlphaComponent(0.8),
                .kern: 4,
            ])
            artist.draw(at: NSPoint(x: 46, y: 440))
            return true
        }
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]),
              let name = LocalArtwork.save(png) else { return nil }
        covers[album.title] = LocalArtwork.file(named: name)
        return covers[album.title]
    }

    @MainActor static func track(_ album: Album, _ index: Int = 0, duration: TimeInterval = 248) -> Track {
        Track(title: album.tracks[index], artist: album.artist, album: album.title, artworkURL: cover(album),
              duration: duration)
    }

    /// A made-up week of listening, oldest first, ending just before the record now playing.
    @MainActor static func history(now: Date) -> PlayHistory {
        var history = PlayHistory()
        let plays: [(album: Int, track: Int, minutesAgo: Double, source: PlayHistory.Source, host: String?, status: PlayHistory.ScrobbleStatus)] = [
            (4, 1, 60 * 26, .anotherMac, "Mac mini", .scrobbled),
            (4, 0, 60 * 26 - 5, .anotherMac, "Mac mini", .scrobbled),
            (3, 0, 60 * 5, .browser, "Bandcamp", .scrobbled),
            (2, 1, 60 * 3, .spotify, nil, .skippedDuplicate("Already on Last.fm")),
            (2, 0, 60 * 3 - 4, .spotify, nil, .scrobbled),
            (1, 1, 75, .appleMusic, nil, .scrobbled),
            (1, 0, 71, .appleMusic, nil, .scrobbled),
            (0, 2, 18, .shazam, nil, .scrobbled),
            (0, 1, 9, .shazam, nil, .queued),
        ]
        for play in plays {
            let id = history.record(track(albums[play.album], play.track), startedAt: now.addingTimeInterval(-play.minutesAgo * 60),
                                    source: play.source, host: play.host)
            history.setScrobble(play.status, service: "lastfm", for: id)
        }
        return history
    }
}
