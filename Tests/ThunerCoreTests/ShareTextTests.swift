import Foundation
import Testing
@testable import ThunerCore

@Suite struct ShareTextTests {
    @Test func fullMessageWithAppleMusicLink() {
        let track = Track(title: "Moan", artist: "Trentemøller", album: "The Last Resort", appleMusicID: "1440769466",
                          spotifyID: "abc123")
        #expect(ShareText.message(for: track)
                == "Now playing: Moan by Trentemøller, from The Last Resort\nhttps://song.link/i/1440769466")
    }

    @Test func spotifyLinkWhenThereIsNoAppleMusicID() {
        let track = Track(title: "Song", artist: "Artist", spotifyID: "4uLU6hMCjMI75M1A2tKUQC")
        #expect(ShareText.link(for: track)?.absoluteString == "https://song.link/s/4uLU6hMCjMI75M1A2tKUQC")
        #expect(ShareText.message(for: track) == "Now playing: Song by Artist\nhttps://song.link/s/4uLU6hMCjMI75M1A2tKUQC")
    }

    @Test func noLinkAndNoAlbumRepeatingTheTitle() {
        let single = Track(title: "Single ", artist: " Artist", album: "Single")
        #expect(ShareText.link(for: single) == nil)
        #expect(ShareText.message(for: single) == "Now playing: Single by Artist")
    }

    @Test func oddIDsAreNotTurnedIntoLinks() {
        #expect(ShareText.link(for: Track(title: "a", artist: "b", appleMusicID: "12/../x")) == nil)
        #expect(ShareText.link(for: Track(title: "a", artist: "b", spotifyID: "a?b")) == nil)
        #expect(ShareText.link(for: Track(title: "a", artist: "b", appleMusicID: "")) == nil)
    }
}
