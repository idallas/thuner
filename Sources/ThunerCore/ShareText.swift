import Foundation

/// What the Share menu sends for the song playing: "Now playing: Song by Artist, from Album" and a link.
public enum ShareText {
    /// A link anyone can open, whatever service they use: song.link (Odesli) finds the song on the others from
    /// its Apple Music or Spotify ID. Nil when ThUNER knows neither.
    public static func link(for track: Track) -> URL? {
        if let id = track.appleMusicID, !id.isEmpty, id.allSatisfy(\.isNumber) {
            return URL(string: "https://song.link/i/\(id)")
        }
        if let id = track.spotifyID, !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber }) {
            return URL(string: "https://song.link/s/\(id)")
        }
        return nil
    }

    /// The text without the link.
    public static func sentence(for track: Track) -> String {
        var text = "Now playing: \(track.title.trimmed) by \(track.artist.trimmed)"
        if let album = track.album?.trimmed, !album.isEmpty, album != track.title.trimmed {
            text += ", from \(album)"
        }
        return text
    }

    /// The whole message, link on its own line, as one piece of text so every app that takes text gets it all
    /// (a separate URL item is dropped by some share extensions, or shown twice by Messages).
    public static func message(for track: Track) -> String {
        guard let link = link(for: track) else { return sentence(for: track) }
        return sentence(for: track) + "\n" + link.absoluteString
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
