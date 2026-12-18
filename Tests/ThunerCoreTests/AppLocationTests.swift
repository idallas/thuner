import Foundation
import Testing
@testable import ThunerCore

@Suite struct AppLocationTests {
    let home = "/Users/someone"

    @Test func recognisesWhereItRuns() {
        #expect(AppLocation.place(of: "/Applications/ThUNER.app", home: home) == .applications)
        #expect(AppLocation.place(of: "/Applications/Music/ThUNER.app", home: home) == .applications)
        #expect(AppLocation.place(of: "/Users/someone/Applications/ThUNER.app", home: home) == .applications)
        #expect(AppLocation.place(of: "/private/var/folders/x1/abc/T/AppTranslocation/1234-5678/d/Thuner.app", home: home)
                == .translocated)
        #expect(AppLocation.place(of: "/Volumes/ThUNER/ThUNER.app", home: home) == .otherVolume)
        #expect(AppLocation.place(of: "/Users/someone/Downloads/Thuner.app", home: home) == .elsewhere)
        #expect(AppLocation.place(of: "/Users/someone/Projects/thuner/build/Thuner.app", home: home) == .buildFolder)
        // Not fooled by a folder whose name only starts the same.
        #expect(AppLocation.place(of: "/ApplicationsOld/ThUNER.app", home: home) == .elsewhere)
    }

    @Test func asksOnlyReleaseBuildsOutsideApplications() {
        func offer(_ place: AppLocation.Place, dev: Bool = false, release: Bool = true, declined: Bool = false) -> Bool {
            AppLocation.shouldOffer(place, isDevelopmentBuild: dev, isReleaseBundleID: release, declined: declined)
        }
        #expect(offer(.translocated))
        #expect(offer(.otherVolume))
        #expect(offer(.elsewhere))
        #expect(!offer(.applications))
        #expect(!offer(.buildFolder))
        #expect(!offer(.translocated, dev: true))
        #expect(!offer(.translocated, release: false))
        // "Don't ask again" holds for a folder of the user's, not for the places it can't keep running from.
        #expect(!offer(.elsewhere, declined: true))
        #expect(offer(.translocated, declined: true))
    }

    @Test func findsTheDiskImageToEject() {
        #expect(AppLocation.volume(of: "/Volumes/ThUNER/ThUNER.app") == "/Volumes/ThUNER")
        #expect(AppLocation.volume(of: "/Applications/ThUNER.app") == nil)
        #expect(AppLocation.volume(of: "/Volumes/ThUNER.app") == nil)
    }
}
