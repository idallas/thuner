import Testing
@testable import ThunerCore

struct SourceRoutesTests {
    @Test func everywhereUntilChosen() {
        let routes = SourceRoutes()
        #expect(routes.services(for: "KCRW (AirPlay)") == nil)
        #expect(routes.filter(["lastfm", "maloja"], for: "Apple Music", id: { $0 }) == ["lastfm", "maloja"])
    }

    @Test func aSourceGoesWhereItsTold() {
        var routes = SourceRoutes()
        routes.set("Shazam", to: ["maloja"])
        #expect(routes.filter(["lastfm", "maloja"], for: "Shazam", id: { $0 }) == ["maloja"])
        #expect(routes.filter(["lastfm", "maloja"], for: "Apple Music", id: { $0 }) == ["lastfm", "maloja"])
        routes.set("Shazam", to: nil)
        #expect(routes.services(for: "Shazam") == nil)
    }

    @Test func airPlaySendersFollowTheGroup() {
        var routes = SourceRoutes()
        routes.set("AirPlay", to: ["maloja"])
        #expect(routes.services(for: "KCRW (AirPlay)") == ["maloja"])
        #expect(!routes.overrides("KCRW (AirPlay)"))
        routes.set("KCRW (AirPlay)", to: ["lastfm", "maloja"])
        #expect(routes.services(for: "KCRW (AirPlay)") == ["lastfm", "maloja"])
        #expect(routes.overrides("KCRW (AirPlay)"))
        // Choosing for the group again resets its senders.
        routes.set("AirPlay", to: ["lastfm"])
        #expect(routes.services(for: "KCRW (AirPlay)") == ["lastfm"])
        #expect(!routes.overrides("KCRW (AirPlay)"))
    }

    @Test func aSenderChoosingItsGroupsChoiceFollowsIt() {
        var routes = SourceRoutes()
        routes.set("AirPlay", to: ["maloja"])
        routes.set("KCRW (AirPlay)", to: ["maloja"])
        #expect(!routes.overrides("KCRW (AirPlay)"))
    }

    @Test func storedAndRead() {
        var routes = SourceRoutes()
        routes.set("Shazam", to: ["b", "a"])
        #expect(routes.plist == ["Shazam": ["a", "b"]])
        #expect(SourceRoutes(plist: routes.plist) == routes)
    }
}
