import Testing
@testable import ThunerCore

struct DeviceMatchTests {
    let apollo = DeviceMatch.Device(uid: "UAD2AudioDeviceUID", name: "Universal Audio Thunderbolt")
    let speakers = DeviceMatch.Device(uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers")

    @Test func savedUIDWins() {
        #expect(DeviceMatch.find(uid: "BuiltInSpeakerDevice", name: "Something else", in: [apollo, speakers])
                == "BuiltInSpeakerDevice")
    }

    @Test func newUIDFoundByName() {
        #expect(DeviceMatch.find(uid: "com_uaudio_driver_UAD2AudioEngine:0", name: "Universal Audio Thunderbolt",
                                 in: [apollo, speakers]) == "UAD2AudioDeviceUID")
    }

    @Test func goneOrUnnamed() {
        #expect(DeviceMatch.find(uid: "old", name: "Universal Audio Thunderbolt", in: [speakers]) == nil)
        #expect(DeviceMatch.find(uid: "old", name: nil, in: [apollo]) == nil)
        #expect(DeviceMatch.find(uid: "old", name: "", in: [apollo]) == nil)
    }

    @Test func twoWithTheNameIsAmbiguous() {
        let other = DeviceMatch.Device(uid: "second", name: "Universal Audio Thunderbolt")
        #expect(DeviceMatch.find(uid: "old", name: "Universal Audio Thunderbolt", in: [apollo, other]) == nil)
    }
}
