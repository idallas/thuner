/// Finding a saved audio device again. macOS identifies devices by a UID that a driver update can change
/// (Universal Audio's went from `com_uaudio_driver_UAD2AudioEngine:0` to `UAD2AudioDeviceUID`), so a device
/// chosen by UID is also remembered by name and found by that when the UID has gone.
public enum DeviceMatch {
    public struct Device: Equatable, Sendable {
        public var uid: String
        public var name: String
        public init(uid: String, name: String) {
            self.uid = uid
            self.name = name
        }
    }

    /// The saved device's UID now: the saved UID if it's there, else the UID of the one device with the saved
    /// name. Nil if neither (unplugged), or if several devices share the name (no telling which was meant).
    public static func find(uid: String, name: String?, in devices: [Device]) -> String? {
        if devices.contains(where: { $0.uid == uid }) { return uid }
        guard let name, !name.isEmpty else { return nil }
        let named = devices.filter { $0.name == name }
        return named.count == 1 ? named[0].uid : nil
    }
}
