import AVFoundation
import AppKit
import Foundation
import Observation
import ServiceManagement
import WidgetKit
import Applug
import ThunerCore
import os

/// Ties capture, the level gate, the state machine, matching, peer coordination and the display together.
/// Everything here runs on the main actor; audio arrives from the tap thread and is hopped over.
@MainActor @Observable
final class AppModel {
    /// The app's one model, for Shortcuts actions (which arrive with no other way to reach it).
    static weak var current: AppModel?
    struct LogEntry: Identifiable {
        let id = UUID()
        let date: Date
        let text: String
    }

    // MARK: Settings (persisted to UserDefaults, so `defaults write com.idallas.thuner …` works over SSH)

    var inputDeviceUID: String? {
        didSet {
            save(inputDeviceUID, "inputDeviceUID")
            // A channel pair picked for one interface means nothing on another.
            if firstChannel != 0, oldValue != inputDeviceUID { firstChannel = 0 } else { restartCapture() }
            gate.thresholdDB = silenceThresholdDB
            applyStreamGain()
        }
    }
    var firstChannel: Int { didSet { save(firstChannel, "firstChannel"); restartCapture(); applyStreamGain() } }
    var thresholdDB: Double {
        didSet { save(thresholdDB, "thresholdDB"); gate.thresholdDB = silenceThresholdDB; applyStreamGain() }
    }
    /// The other ThUNER to give way to while it plays (nil: no one). Saved as "" for no one, so a copy from before
    /// "Defer to" can tell it was never set (see `migratingSecondary`).
    var deferTo: String? {
        didSet {
            defaults.set(deferTo ?? "", forKey: "deferTo")
            migratingSecondary = false
            deferralChanged()
        }
    }
    /// 0 keeps the last cover up indefinitely.
    var idleImageMinutes: Double { didSet { save(idleImageMinutes, "idleImageMinutes"); applyTiming() } }
    /// The Tuneshine to use; empty means automatic (the first one found on the network).
    var tuneshineHost: String {
        didSet {
            save(tuneshineHost, "tuneshineHost")
            Task { await checkTuneshine() }
        }
    }

    /// Tuneshines found on the network over Bonjour.
    private(set) var discoveredTuneshines: [TuneshineBrowser.Device] = []

    /// What ThUNER actually connects to: the chosen address, or the first Tuneshine found.
    var effectiveTuneshineHost: String? {
        tuneshineHost.isEmpty ? discoveredTuneshines.first?.host : tuneshineHost
    }
    /// Off by default: on the main Mac, the mic also hears Spotify/Apple Music that Silicio already scrobbles.
    var scrobblingEnabled: Bool {
        didSet {
            save(scrobblingEnabled, "scrobblingEnabled")
            if scrobblingEnabled { catchUpScrobbling() }
        }
    }
    /// Scrobbling is on in Settings and a service is connected, so the Scrobble switch (Radio Mode's opposite) can
    /// do something.
    var canScrobble: Bool { scrobblingEnabled && hasScrobbleService }

    /// Sources switched off for scrobbling (Settings → Scrobbling → Scrobble from, or the Scrobble button while
    /// one plays), by the name shown for them; AirPlay senders follow the "AirPlay" switch unless overridden.
    /// Remembered: `scrobbleSourcesOff` and `scrobbleSourcesOn` in UserDefaults.
    var scrobbleSources = SourceSwitches() {
        didSet {
            if scrobbleSources != oldValue {
                save(scrobbleSources.off.sorted(), "scrobbleSourcesOff")
                save(scrobbleSources.on.sorted(), "scrobbleSourcesOn")
            }
        }
    }
    /// Where each source's scrobbles go, when not to every service (Settings → Scrobbling → Scrobble from).
    /// Remembered: `scrobbleRoutes` in UserDefaults, source → service ids.
    var scrobbleRoutes = SourceRoutes() {
        didSet { if scrobbleRoutes != oldValue { save(scrobbleRoutes.plist, "scrobbleRoutes") } }
    }

    func setScrobbleRoute(_ source: String, to services: Set<String>?) {
        scrobbleRoutes.set(source, to: services)
        let where_ = services.map { ids in scrobbleServiceChoices.filter { ids.contains($0.id) }.map(\.name) }
        note("Scrobbles from \(source) go to \(where_.map { $0.isEmpty ? "no service" : $0.joined(separator: ", ") } ?? "every service")")
    }

    /// The services a source can be sent to, for Settings: Last.fm when connected, then the ListenBrainz-style ones.
    var scrobbleServiceChoices: [(id: String, name: String)] {
        var choices: [(id: String, name: String)] = []
        if lastFMUser != nil { choices.append(("lastfm", "Last.fm")) }
        for config in listenBrainzConfigs where config.enabled { choices.append((config.id.uuidString, config.name)) }
        return choices
    }

    /// Of these services, the ones a source's plays go to.
    private func routed(_ services: [any ScrobbleService], for source: String?) -> [any ScrobbleService] {
        scrobbleRoutes.filter(services, for: source, id: { $0.id })
    }

    /// The source of what's playing (or shown from the other Mac), as the Scrobble button and the history name it.
    var currentScrobbleSource: String? {
        if peerHasControl, let remote { return remote.host }
        if let player = activePlayer { return player.name }
        if scrobbles.play != nil || machine.state == .playing { return PlayHistory.Source.shazam.rawValue }
        return nil
    }
    /// A talk show over AirPlay is playing here: shown, but never scrobbled, so the Scrobble button has nothing to do
    /// (pressing it would only flip the station's switch for the songs after).
    var playingNotMusic: Bool { !peerHasControl && activePlayer?.notMusic == true }
    /// Scrobbling, as far as the source playing is concerned: on in Settings, a service connected, not paused,
    /// and the source not switched off.
    var scrobbleButtonOn: Bool {
        // Demo mode has no scrobbling service, but its screenshots should show the button as most people see it.
        (canScrobble || Demo.isOn) && !playingNotMusic && !radioMode && (currentScrobbleSource.map(scrobbleSources.allows) ?? true)
    }
    var scrobbleButtonHelp: String {
        guard canScrobble else { return "Set up scrobbling in Settings → Scrobbling" }
        if playingNotMusic { return "\(activePlayer?.name ?? "This") isn't playing music, so it isn't scrobbled" }
        if radioMode { return "Scrobbling paused: click to scrobble again" }
        guard let source = currentScrobbleSource else { return "Scrobbling: click to pause it for now" }
        return scrobbleSources.allows(source)
            ? "Scrobbling \(source): click to stop scrobbling \(source) (remembered)"
            : "Not scrobbling \(source): click to scrobble \(source) (remembered)"
    }
    /// The Scrobble button (panel, ⋯ menu, controls): about the source playing, else everything.
    func toggleScrobble() {
        guard !playingNotMusic else {
            note("\(activePlayer?.name ?? "This") isn't playing music, so there's nothing to scrobble")
            return
        }
        let source = currentScrobbleSource
        let r = SourceSwitches.press(source: source, paused: radioMode, sources: scrobbleSources)
        let turnedOn = source.map { !scrobbleSources.allows($0) && r.sources.allows($0) } ?? false
        if r.sources != scrobbleSources {
            scrobbleSources = r.sources
            if let source { note(r.sources.allows(source) ? "Scrobbling \(source) again" : "Not scrobbling \(source) from now on") }
        }
        if r.paused != radioMode { radioMode = r.paused }
        // Switched on mid-track: this track counts (radio mode's own change already catches up).
        if turnedOn, !radioMode { catchUpScrobbling() }
    }
    /// Settings → Scrobbling → Scrobble from.
    func setScrobbleSource(_ source: String, on: Bool) {
        let before = scrobbleSources
        scrobbleSources.set(source, on: on)
        guard scrobbleSources != before else { return }
        let what = SourceSwitches.isGroup(source) ? "anything over AirPlay" : source
        note(on ? "Scrobbling \(what) again" : "Not scrobbling \(what) from now on")
        if on, !radioMode, let playing = currentScrobbleSource, scrobbleSources.allows(playing), !before.allows(playing) {
            catchUpScrobbling()
        }
    }
    /// The rows Settings lists: every source seen in the history, plus any switched on or off or sent somewhere by hand, with
    /// AirPlay senders under their group.
    var scrobbleSourceRows: [SourceSwitches.Row] {
        SourceSwitches.rows(for: Set(history.entries.map(\.sourceName)).union(scrobbleSources.off).union(scrobbleSources.on)
            .union(scrobbleRoutes.routes.keys))
    }

    // MARK: Notifications

    /// Settings → Display → Notifications: a macOS notification (cover, song, artist, where it's playing) when the
    /// track changes. Off by default. Turning it on asks macOS for permission, once.
    var notifyTrackChanges: Bool {
        didSet {
            save(notifyTrackChanges, "notifyTrackChanges")
            if notifyTrackChanges { notifier.requestAuthorization() }
        }
    }
    /// Sources switched off for notifications, by the name shown for them, AirPlay senders following the "AirPlay"
    /// switch; Apple Music and Spotify unless switched on, since they show their own. `notificationSourcesOff`
    /// and `notificationSourcesOn` in UserDefaults.
    var notificationSources = SourceSwitches.forNotifications() {
        didSet {
            if notificationSources != oldValue {
                save(notificationSources.off.sorted(), "notificationSourcesOff")
                save(notificationSources.on.sorted(), "notificationSourcesOn")
            }
        }
    }
    let notifier = TrackNotifier()

    /// Settings → Display → Notifications → Notify for.
    func setNotificationSource(_ source: String, on: Bool) {
        let before = notificationSources
        notificationSources.set(source, on: on)
        guard notificationSources != before else { return }
        let what = SourceSwitches.isGroup(source) ? "anything over AirPlay" : source
        note(on ? "Notifying for \(what)" : "Not notifying for \(what)")
    }
    /// The rows Settings lists: everything in the history plus any switched on or off by hand (so Apple Music and
    /// Spotify show from the start), and Shazam, with AirPlay senders under their group.
    var notificationSourceRows: [SourceSwitches.Row] {
        SourceSwitches.rows(for: Set(history.entries.map(\.sourceName)).union(notificationSources.off)
            .union(notificationSources.on).union([PlayHistory.Source.shazam.rawValue]))
    }
    /// The source of what's shown, as the history names it, for a notification.
    var shownSource: (kind: PlayHistory.Source, name: String)? {
        if peerHasControl, let remote { return (.anotherMac, remote.host) }
        if let player = activePlayer {
            let kind: PlayHistory.Source = switch player.source {
            case .appleMusic: .appleMusic
            case .spotify: .spotify
            case .browser: .browser
            case .nowPlaying: .nowPlaying
            }
            return (kind, player.name)
        }
        if machine.state == .playing { return (.shazam, PlayHistory.Source.shazam.rawValue) }
        return nil
    }
    /// The shown track changed to a new song: tell the user, if notifications are on for its source.
    private func notifyIfNewSong(_ track: Track, after previous: Track?) {
        guard notifyTrackChanges, activePlayer?.notMusic != true,
              TrackNotifications.isNewSong(from: previous, to: track), let source = shownSource else { return }
        guard notificationSources.allows(source.name) else { return }
        notifier.notify(track, content: TrackNotifications.content(for: track, source: source.kind, sourceName: source.name))
    }

    /// Radio mode: keep listening and showing covers, but don't send anything to scrobbling services.
    var radioMode: Bool {
        didSet {
            guard radioMode != oldValue else { return }
            save(radioMode, "radioMode")
            missedScrobble = nil  // nothing heard in radio mode gets scrobbled after the fact
            note(radioMode ? "Scrobbling paused" : "Scrobbling again")
        }
    }
    /// The welcome tour has been done (or skipped). Until then, nothing asks for permissions on its own: the
    /// tour asks for each one at the step that needs it.
    var onboardingComplete: Bool { didSet { save(onboardingComplete, "onboardingComplete") } }
    /// Other ThUNERs found on the network, by host name.
    private(set) var otherThuners: [String] = [] {
        didSet { if streamReceiver == nil, !streamSource.isEmpty { applyStreamReceiver() } }
    }

    // MARK: Streaming (sharing this Mac's input with another ThUNER, or listening to one)

    /// Send this Mac's input to any ThUNER that asks for it.
    var streamSharing: Bool {
        didSet {
            save(streamSharing, "streamSharing")
            streamSender.sharing = streamSharing
            restartCapture()
        }
    }
    /// The ThUNER to listen to, by host name; `AppModel.streamThisMac` for this Mac's own input (a test); empty
    /// for off.
    var streamSource: String {
        didSet {
            save(streamSource, "streamSource")
            if !streamSource.isEmpty { defaults.set(streamSource, forKey: "lastStreamSource") }
            applyStreamReceiver()
        }
    }

    /// Who the panel's Listen button would listen to: the Mac listened to last, else the first ThUNER found.
    var listenCandidate: String? {
        if let last = defaults.string(forKey: "lastStreamSource"), !last.isEmpty, last != Self.streamThisMac { return last }
        return otherThuners.first
    }

    /// The panel's Listen button: stop listening, or listen again to the last Mac (or the first one found).
    func toggleListening() {
        if !streamSource.isEmpty {
            streamSource = ""
        } else if let next = listenCandidate {
            streamSource = next
        }
    }
    var streamMethod: StreamMethod { didSet { save(streamMethod.rawValue, "streamMethod"); applyStreamReceiver() } }
    /// Resilient's least buffer (it grows from measured jitter), 2 ms by default.
    var streamMarginMs: Double { didSet { save(streamMarginMs, "streamMarginMs"); applyStreamReceiver() } }
    /// How resilient's buffer comes back down after a spike (adaptive by default since 2026-12-16: on Wi-Fi,
    /// shrinking a few seconds after each spike meant a dropout at the next one).
    var streamBufferAdapt: BufferAdapt { didSet { save(streamBufferAdapt.rawValue, "streamBufferAdapt"); applyStreamReceiver() } }
    /// Raw's safety margin beyond one output buffer, 5 ms by default: 3 ms gave several dropouts a minute even on
    /// gigabit Ethernet (2026-11-03), from the output callback's own timing rather than the network.
    var streamRawMarginMs: Double { didSet { save(streamRawMarginMs, "streamRawMarginMs"); applyStreamReceiver() } }
    /// The margin the chosen method uses, for the pickers.
    var streamMethodMarginMs: Double {
        get { streamMethod == .raw ? streamRawMarginMs : streamMarginMs }
        set { if streamMethod == .raw { streamRawMarginMs = newValue } else { streamMarginMs = newValue } }
    }
    /// Nil for the system's default output.
    var streamOutputUID: String? {
        didSet {
            save(streamOutputUID, "streamOutputUID")
            // The same interface found under a new UID: keep its channels; the caller restarts the receiver.
            if rebindingStreamOutput { return }
            refreshOutputDevices()
            streamOutputName = selectedStreamOutput?.name
            save(streamOutputName, "streamOutputName")
            // A channel pair picked for one interface means nothing on another.
            if streamOutputChannel != 0, oldValue != streamOutputUID { streamOutputChannel = 0 } else { applyStreamReceiver() }
        }
    }
    /// The chosen output's name, to find it again if a driver update changes its UID (`DeviceMatch`).
    @ObservationIgnored private var streamOutputName = UserDefaults.standard.string(forKey: "streamOutputName")
    @ObservationIgnored private var rebindingStreamOutput = false
    /// What Settings shows for a chosen output that isn't connected.
    var missingStreamOutputLabel: String? {
        guard let uid = streamOutputUID, selectedStreamOutput == nil else { return nil }
        return "\(streamOutputName ?? uid) (not connected)"
    }

    /// Looks for the chosen output: remembers its name while it's there, and if its UID has gone but one device
    /// has its name, switches to that UID (channels kept). True if it switched.
    @discardableResult private func rebindStreamOutputIfNeeded() -> Bool {
        guard let uid = streamOutputUID else { return false }
        refreshOutputDevices()
        if let device = selectedStreamOutput {
            if device.name != streamOutputName {
                streamOutputName = device.name
                save(device.name, "streamOutputName")
            }
            return false
        }
        let devices = outputDevices.map { DeviceMatch.Device(uid: $0.uid, name: $0.name) }
        guard let found = DeviceMatch.find(uid: uid, name: streamOutputName, in: devices), found != uid else { return false }
        note("Stream output \(streamOutputName ?? found) has a new ID (\(found), was \(uid)); playing to it")
        rebindingStreamOutput = true
        streamOutputUID = found
        rebindingStreamOutput = false
        return true
    }
    /// Zero-based first channel of the output pair, for interfaces with more than two outputs.
    var streamOutputChannel: Int { didSet { save(streamOutputChannel, "streamOutputChannel"); applyStreamReceiver() } }
    var selectedStreamOutput: AudioInputDevice? {
        outputDevices.first { $0.uid == streamOutputUID }
    }
    nonisolated static let streamThisMac = "This Mac"
    /// The stream password (both Macs need the same one): seals and encrypts everything between them. Kept in the
    /// Keychain; empty for none.
    var streamPassword: String {
        didSet {
            guard streamPassword != oldValue else { return }
            if streamPassword.isEmpty { Keychain.delete(account: "stream-password") } else { Keychain.write(streamPassword, account: "stream-password") }
            applyStreamPassword()
        }
    }
    @ObservationIgnored private var streamCipher: StreamCipher?
    /// Watches for `defaults write com.idallas.thuner streamPassword …` (a Mac without a screen) while running.
    @ObservationIgnored private var passwordWatcher: NSKeyValueObservation?

    /// A password written to the preferences goes into the Keychain (and out of the readable preferences) and
    /// takes effect at once; an empty one clears it.
    private func adoptTypedPassword() {
        guard let typed = defaults.string(forKey: "streamPassword") else { return }
        defaults.removeObject(forKey: "streamPassword")
        note(typed.isEmpty ? "Stream password cleared" : "Stream password set")
        streamPassword = typed
    }

    private func applyStreamPassword() {
        streamCipher = StreamCipher(password: streamPassword)
        streamSender.cipher = streamCipher
        applyStreamReceiver()
    }
    /// Who's listening to this Mac.
    private(set) var streamListeners: [String] = []
    /// While listening: the playout's numbers, what the other Mac says it's sending, and any problem.
    private(set) var streamStats: PlayoutStats?
    private(set) var streamSenderStatus: StreamWire.Status?
    private(set) var streamProblem: String?
    /// The Mac being listened to wants a password this Mac doesn't have (none, or a different one): the panel and
    /// the Stream window ask for it rather than only saying so.
    var streamNeedsPassword: Bool { streamSenderStatus?.password == .needed }
    /// It has no password while this Mac has one.
    var streamNeedsNoPassword: Bool { streamSenderStatus?.password == .notSet }
    private(set) var outputDevices: [AudioInputDevice] = []
    @ObservationIgnored private let streamSender = AudioStreamSender()
    @ObservationIgnored private var streamReceiver: AudioStreamReceiver?
    @ObservationIgnored private var lastStreamLog = Date.distantPast
    /// Since when the Mac to listen to hasn't been found (nil once it is, or while not listening).
    @ObservationIgnored private var streamLookingSince: Date?

    /// The listening session in progress (totals that survive quiet gaps, a minute-by-minute history), and past
    /// sessions, saved to Application Support/Thuner/stream-log.json.
    private(set) var streamSession: StreamSession?
    private(set) var streamLog = StreamLog()
    @ObservationIgnored private var streamRecorder: StreamSessionRecorder?
    @ObservationIgnored private var lastStreamRecord = Date.distantPast
    @ObservationIgnored private var lastStreamLogSave = Date.distantPast
    @ObservationIgnored private var lastStreamSessionShown = Date.distantPast

    /// Peak levels on both sides of the stream while listening (dBFS, with meter falloff), for the meters and
    /// Twist Commando. `source` is the other Mac's input as it measured it; nil if it hasn't said lately.
    struct Stereo: Equatable {
        var left: Double
        var right: Double
        static let silent = Stereo(left: -160, right: -160)
    }
    private(set) var streamSourceLevels: Stereo?
    private(set) var streamPlayedLevels = Stereo.silent
    @ObservationIgnored private var streamLevelTimer: Timer?

    /// Levels are read 20 times a second while something shows them: this Mac's stream meters (while listening to
    /// a stream), or a meter another app (Twist Commando, Action Hero) is watching.
    private func updateLevelPolling() {
        quietMeters.removeAll()
        let wanted = streamReceiver != nil || (twistCommandoEnabled && !applug.watchedMeters.isEmpty)
        if wanted, streamLevelTimer == nil {
            scheduleLevelPolling(every: Self.levelPollFast)
        } else if !wanted, streamLevelTimer != nil {
            streamLevelTimer?.invalidate()
            streamLevelTimer = nil
        }
        if streamReceiver == nil, streamSourceLevels != nil || streamPlayedLevels != .silent {
            streamSourceLevels = nil
            streamPlayedLevels = .silent
            controls.refreshStreamLevels()
        }
    }

    /// 20 times a second while there's something to see; twice a second once everything has been quiet for a couple
    /// of seconds (listening to a stream that isn't playing, the mic hearing a silent room): 20 a second then kept
    /// ThUNER busy all day for meters sitting at the bottom. The first sound brings it straight back.
    private static let levelPollFast: TimeInterval = 0.05
    private static let levelPollSlow: TimeInterval = 0.5
    @ObservationIgnored private var quietPolls = 0
    @ObservationIgnored private var inputLoud = false

    private func scheduleLevelPolling(every interval: TimeInterval) {
        guard streamLevelTimer?.timeInterval != interval else { return }
        streamLevelTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollLevels() }
        }
        timer.tolerance = interval / 5
        streamLevelTimer = timer
        quietPolls = 0
    }

    private func pollLevels() {
        defer { adjustLevelPolling() }
        // Peaks since the last read go to the watching apps as they are (they do their own falloff).
        let input = capture.peaks.takeIfFresh()
        let stream = streamReceiver?.takeLevels()
        inputLoud = input.map { max($0.left, $0.right) > Self.quietLevel } ?? false
        if twistCommandoEnabled, !applug.watchedMeters.isEmpty {
            if let input { sendMeter("inputLevel", input.left, input.right) }
            if let source = stream?.source { sendMeter("streamSourceLevel", source.left, source.right) }
            if let played = stream?.received { sendMeter("streamLevel", played.left, played.right) }
        }
        guard let stream else { return }
        // On screen they jump up and fall back 15 dB a second, like a hardware meter.
        func fall(_ old: Double, _ new: Double?) -> Double { max(new ?? -160, old - 0.75, -160) }
        if stream.sourceAlive {
            let old = streamSourceLevels ?? .silent
            let source = Stereo(left: fall(old.left, stream.source?.left), right: fall(old.right, stream.source?.right))
            if source != streamSourceLevels { streamSourceLevels = source }
        } else if streamSourceLevels != nil {
            streamSourceLevels = nil
        }
        let played = Stereo(left: fall(streamPlayedLevels.left, stream.received?.left),
                            right: fall(streamPlayedLevels.right, stream.received?.right))
        if played != streamPlayedLevels { streamPlayedLevels = played }
        controls.refreshStreamLevels()
    }

    /// Quiet: nothing new above the watching apps' floor, and the on-screen meters have fallen to it.
    private func adjustLevelPolling() {
        func loud(_ levels: Stereo?) -> Bool { levels.map { max($0.left, $0.right) > Self.quietLevel } ?? false }
        let busy = inputLoud || loud(streamSourceLevels) || loud(streamPlayedLevels)
        if busy {
            scheduleLevelPolling(every: Self.levelPollFast)
        } else if streamLevelTimer?.timeInterval == Self.levelPollFast {
            quietPolls += 1
            if quietPolls >= 40 { scheduleLevelPolling(every: Self.levelPollSlow) }  // 2 s
        }
    }
    /// Meters sent once as quiet and not since: a watching app's meter falls
    /// on its own, so silence 20 times a second only woke both apps.
    @ObservationIgnored private var quietMeters: Set<String> = []
    /// At or under this (dBFS), a level is quiet: below what the watching
    /// apps show (Twist Commando's meters start at -60).
    private static let quietLevel = -60.0
    /// `LevelReadout`'s margin around `quietLevel`.
    private static let meterMargin = 2.0

    private func sendMeter(_ id: String, _ left: Double, _ right: Double) {
        // The same floor as the meters' text (`LevelReadout`: silent until above −58, silent again under −62),
        // so a watching app's meter doesn't twitch at noise ThUNER itself shows as −∞.
        let wasQuiet = quietMeters.contains(id)
        let peak = max(left, right)
        if wasQuiet ? peak <= Self.quietLevel + Self.meterMargin : peak < Self.quietLevel - Self.meterMargin {
            guard quietMeters.insert(id).inserted else { return }
            applug.sendMeter(id, levels: [-160, -160])
            return
        }
        quietMeters.remove(id)
        applug.sendMeter(id, levels: [left, right])
    }

    /// Since when the input has been silent (the gate closed), for pausing a shared stream.
    @ObservationIgnored private var silentSince: Date? = Date()
    /// How long the input stays silent before a shared stream pauses (listeners then close their outputs).
    static let streamIdleAfter: TimeInterval = 60
    /// Listening to a stream, but nothing's playing there, so this Mac's output is closed.
    private(set) var streamQuiet = false
    /// Microphone permission granted (refreshed after asking).
    private(set) var micAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @ObservationIgnored private var networkStarted = false

    /// Offer ThUNER's controls to other apps on this Mac over Applug (Action Hero, Twist Commando).
    /// Kept under its old name so the setting carries over.
    var twistCommandoEnabled: Bool {
        didSet {
            save(twistCommandoEnabled, "twistCommandoEnabled")
            twistCommandoEnabled ? applug.start() : applug.stop()
        }
    }
    /// Twist Commando's version while it's connected.
    private(set) var twistCommandoVersion: String?
    /// The apps using ThUNER's controls now ("Twist Commando 0.14.0", "Action Hero").
    private(set) var controlConsumers: [String] = []
    /// The Tuneshine's brightness (1–100), when known.
    private(set) var tuneshineBrightness: Int?
    @ObservationIgnored private var brightnessWrite: DispatchWorkItem?
    @ObservationIgnored private lazy var applug = makeApplug()

    /// Serve the web display (a pretend Tuneshine or large cover for any screen on the network).
    var webDisplayEnabled: Bool {
        didSet {
            save(webDisplayEnabled, "webDisplayEnabled")
            if !webDisplayEnabled { webDisplay.stop() } else if networkStarted { startWebDisplay() }
        }
    }
    /// Who can reach the web display and API: this Mac only (a laptop on other people's networks, say), this
    /// Mac's local network (the default: not through a VPN such as a work VPN or Tailscale), or anywhere.
    var webDisplayReach: WebDisplayServer.Reach {
        didSet {
            save(webDisplayReach.rawValue, "webDisplayReach")
            if webDisplayEnabled, networkStarted { startWebDisplay() }
        }
    }
    var webDisplayLocalOnly: Bool { webDisplayReach == .thisMac }
    @ObservationIgnored let webDisplay = WebDisplayServer()

    private func startWebDisplay() {
        webDisplay.activityProvider = { after, level, limit in ActivityStore.shared.entries(after: after, level: level, limit: limit) }
        let web = webDisplay
        ActivityStore.shared.onEntry = { entry in web.activityEvent(entry) }
        webDisplay.start(port: WebDisplayServer.defaultPort, reach: webDisplayReach)
    }

    /// Token for changing things through the HTTP API from other devices (this Mac doesn't need it).
    private(set) var apiToken: String

    func regenerateAPIToken() {
        apiToken = Self.makeToken()
        save(apiToken, "apiToken")
        webDisplay.setToken(apiToken)
    }

    private static func makeToken() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        return String((0..<20).map { _ in alphabet.randomElement()! })
    }

    /// Addresses for the web display: this Mac's .local name (for other devices) and localhost.
    var webDisplayURL: URL {
        if webDisplayLocalOnly { return URL(string: "http://localhost:\(WebDisplayServer.defaultPort)/")! }
        guard let local = MacName.local else { return URL(string: "http://localhost:\(WebDisplayServer.defaultPort)/")! }
        return URL(string: "http://\(local).local:\(WebDisplayServer.defaultPort)/")!
    }

    /// What to give Web Scrobbler as its Webhook's API URL. The browser is on this Mac, so localhost.
    var webScrobblerURL: String {
        "http://localhost:\(WebDisplayServer.defaultPort)/webscrobbler?token=\(apiToken)"
    }

    /// Where a cover saved by LocalArtwork can be loaded from: ThUNER's web server at this Mac's IP address (so the
    /// Tuneshine and other Macs can fetch it), localhost when the server is for this Mac only, or the file itself
    /// when the server is off (then only this Mac shows it).
    func localArtworkURL(_ name: String) -> URL {
        if webDisplayEnabled {
            let host = webDisplayLocalOnly ? "localhost" : (LocalArtwork.localIPv4() ?? "localhost")
            if let url = URL(string: "http://\(host):\(WebDisplayServer.defaultPort)/artwork/\(name)") { return url }
        }
        return LocalArtwork.folder.appendingPathComponent(name)
    }

    func openWebDisplay(mode: String = "tuneshine") {
        if let url = URL(string: "http://localhost:\(WebDisplayServer.defaultPort)/?mode=\(mode)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Use the Music / Spotify apps' own now-playing info instead of Shazam while they're playing.
    var useAppleMusic: Bool { didSet { save(useAppleMusic, "useAppleMusic"); playerChanged() } }
    var useSpotify: Bool { didSet { save(useSpotify, "useSpotify"); playerChanged() } }
    /// Follow websites through the Web Scrobbler browser extension (its Webhook pointed at `webScrobblerURL`).
    var useWebScrobbler: Bool { didSet { save(useWebScrobbler, "useWebScrobbler"); playerChanged() } }
    /// Follow anything else macOS shows as playing (other apps, browsers) through NowPlayingHelper.
    var useNowPlaying: Bool {
        didSet {
            save(useNowPlaying, "useNowPlaying")
            if useNowPlaying { nowPlaying.start() } else { nowPlaying.stop() }
            playerChanged()
        }
    }
    /// When a player stops, keep the mic off until asked (Listen in the panel) instead of turning it on.
    var askBeforeMicAfterPlayer: Bool {
        didSet {
            save(askBeforeMicAfterPlayer, "askBeforeMicAfterPlayer")
            if !askBeforeMicAfterPlayer, heldAfterPlayer != nil { listenAfterPlayer() }
        }
    }
    /// The player that just stopped, while the mic waits to be asked back on. Not saved.
    private(set) var heldAfterPlayer: String?
    /// Check Last.fm for the same play (Silicio, Spotify's own scrobbling, another Mac) before scrobbling.
    var skipDuplicateScrobbles: Bool { didSet { save(skipDuplicateScrobbles, "skipDuplicateScrobbles") } }
    /// Input devices left out of the menu's picker (by UID).
    var hiddenInputUIDs: Set<String> { didSet { save(Array(hiddenInputUIDs), "hiddenInputUIDs") } }
    /// Animate the menu bar icon as a slow, stepped level meter while something's playing.
    var animateMenuBarIcon: Bool { didSet { save(animateMenuBarIcon, "animateMenuBarIcon") } }
    /// The menu bar panel is pinned open as its own floating window (restored at launch).
    var panelPinned: Bool { didSet { save(panelPinned, "panelPinned") } }
    /// What the menu bar icon shows.
    var menuBarIconKind: MenuBarIcon.Kind {
        // A player (AirPlay, Spotify…) in charge is playing, whatever the mic's state; so is another Mac this one
        // defers to (playing its stream, say), when this Mac's mic is off anyway. Otherwise a pause comes first,
        // so you can see at a glance whether this Mac's mic is listening; it shows again once the other Mac stops.
        if activePlayer != nil { return iconMetering ? .meter : .playing }
        if peerHasControl { return .elsewhere(playing: remote?.track != nil) }
        if micEnabled, pausedManually { return .paused(auto: false) }
        if micEnabled, autoPaused { return .paused(auto: true) }
        if iconMetering { return .meter }
        return switch machine.state {
        case .idle: .idle
        case .identifying: .identifying
        case .playing: .playing
        }
    }
    var showFloatingCover: Bool { didSet { save(showFloatingCover, "showFloatingCover"); applyFloatingCover() } }
    /// Only show the floating cover while something's playing (hide it once the audio goes quiet).
    /// The floating cover never hides by itself (a paused player's play button has to stay reachable); after a
    /// while with nothing playing it dims, on the last cover shown, unless this is off.
    var floatingCoverDims: Bool { didSet { save(floatingCoverDims, "floatingCoverDims") } }
    /// The floating cover is dimmed now: nothing has played, and no player is paused, for `coverDimAfter`.
    private(set) var floatingCoverDimmed = false
    /// The last track shown, kept for the floating cover after the display clears (and across relaunches).
    private(set) var lastShownTrack: Track? {
        didSet {
            if let lastShownTrack, let data = try? JSONEncoder().encode(lastShownTrack) {
                defaults.set(data, forKey: "floatingCoverTrack")
            }
        }
    }
    @ObservationIgnored private var coverQuietSince: Date?
    static let coverDimAfter: TimeInterval = 300

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                note("Launch at login: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Live state for the UI

    let updater = Updater()

    private(set) var devices: [AudioInputDevice] = [] { didSet { if devices != oldValue { applyStreamGain() } } }
    private(set) var levelDB: Double = -160
    /// Whether the menu bar icon is a meter now (playing, with the animation on). Only this decides the icon's
    /// image, so the image changes when metering starts or stops, never as the needle moves.
    private(set) var iconMetering = false
    /// Where the menu bar meter's needle points, 0 (left) to 1 (right). The needle is a Core Animation layer over
    /// the icon (`MenuBarMeterView`), which glides there by itself.
    private(set) var iconMeter: Double = 0.5
    @ObservationIgnored private var smoothedLevelDB: Double = -160
    private(set) var machine = NowPlayingMachine()
    private(set) var captureError: String?
    /// Other Macs can be heard but not reached: macOS is refusing ThUNER the local network until it's relaunched
    /// (see `UDP.unreachableSinceDate`).
    private(set) var localNetworkBlocked = false
    private(set) var micDenied = false
    private(set) var log: [LogEntry] = []
    /// A confirmed track this Mac didn't push because the Mac it defers to had the display.
    private(set) var deferredPush: Track?

    /// The Music or Spotify app playing right now, when it's being used instead of Shazam.
    private(set) var activePlayer: PlayerMonitor.Snapshot?

    // MARK: Playback controls

    /// What the playback controls act on: the most recently active of Apple Music, Spotify and a website that's still
    /// open (for a website, its browser).
    /// A paused one counts only while ThUNER isn't showing something else (the record on the Mac this one defers to, say).
    private(set) var controllablePlayer: PlayerMonitor.Snapshot?
    /// The controls the app macOS says is playing takes (KCRW over AirPlay: play and stop, no skipping); nil if it didn't say.
    private(set) var nowPlayingCommands: Set<String>?

    /// Whether the player the controls act on takes this command. Apple Music, Spotify and websites take them all;
    /// an app read through macOS's Now Playing takes what it says it does.
    func canSend(_ command: PlayerControl.Command) -> Bool {
        guard let player = controllablePlayer else { return false }
        guard player.source == .nowPlaying, let commands = nowPlayingCommands else { return true }
        return switch command {
        // A live stream (KCRW over AirPlay) has stop rather than pause; Control Center's pause button stops it.
        case .playPause: commands.contains("playpause")
            || (player.isPlaying ? commands.contains("pause") || commands.contains("stop") : commands.contains("play"))
        case .next: commands.contains("next")
        case .previous: commands.contains("previous")
        }
    }

    /// Shown for a while when a control couldn't be used (ThUNER not allowed to control the app, say).
    private(set) var playbackProblem: String?
    /// The Privacy & Security pane that would fix `playbackProblem`, if a permission is the problem.
    private(set) var playbackProblemSettings: String?
    @ObservationIgnored private var playbackProblemTask: Task<Void, Never>?

    @ObservationIgnored private var lastControllableCheck = Date.distantPast

    private func updateControllablePlayer() {
        var player = players.latest.values.filter { PlayerControl.isRunning($0) }.max { $0.receivedAt < $1.receivedAt }
        if let p = player, !p.isPlaying {
            if peerHasControl || shownTrack.map({ !$0.isSameSong(as: p.track) }) == true { player = nil }
        }
        if player != controllablePlayer {
            // A permission notice is about one app: once another (or none) is the one controlled, it's stale.
            if playbackProblemSettings != nil, player?.name != controllablePlayer?.name { dismissPlaybackProblem() }
            controllablePlayer = player
        }
    }

    /// Play/pause or skip in the player the controls act on. The first time for each app, macOS asks whether
    /// ThUNER may control it; for a website, whether it may press media keys (Accessibility).
    func playback(_ command: PlayerControl.Command) {
        Task { _ = await playbackResult(command) }
    }

    /// Does it, and says what happened (for Shortcuts): "Playing", or what got in the way.
    func playbackResult(_ command: PlayerControl.Command) async -> String {
        guard let player = controllablePlayer else {
            let text = "Nothing to control: playback controls work with Apple Music, Spotify and websites"
            showPlaybackProblem(text)
            return text
        }
        let name = player.name
        guard canSend(command) else {
            let text = switch command {
            case .playPause: "\(name) can't be \(player.isPlaying ? "paused" : "played") from here"
            case .next, .previous: "\(name) can't skip tracks"
            }
            showPlaybackProblem(text)
            return text
        }
        switch await PlayerControl.send(command, to: player) {
        case .done:
            dismissPlaybackProblem()
            switch command {
            case .playPause: return player.isPlaying ? "\(name) paused" : "\(name) playing"
            case .next: return "\(name): next track"
            case .previous: return "\(name): previous track"
            }
        case .notRunning:
            let text = "\(player.browser?.name ?? name) isn't open"
            showPlaybackProblem(text)
            return text
        case .notAllowed:
            // Not the path in System Settings: macOS 27.3 renames these sections. The panel's button opens the pane.
            let keys = player.source == .browser || player.source == .nowPlaying
            let text = keys
                ? "macOS didn't let ThUNER press media keys for \(name). Allow it in Privacy & Security (Accessibility)."
                : "macOS didn't let ThUNER control \(name). Allow it in Privacy & Security (Automation)."
            showPlaybackProblem(text, settings: keys ? "Privacy_Accessibility" : "Privacy_Automation")
            return text
        case .timedOut:
            let text = "\(name) didn't answer in time. If macOS asked whether ThUNER may control it, answer and try again."
            showPlaybackProblem(text)
            return text
        case .failed(let message):
            let text = "\(name) didn't respond (\(message))"
            showPlaybackProblem(text)
            return text
        }
    }

    /// - Parameter settings: the Privacy & Security pane that fixes it, for the panel's button.
    private func showPlaybackProblem(_ text: String, settings: String? = nil) {
        note(text)
        playbackProblem = text
        playbackProblemSettings = settings
        playbackProblemTask?.cancel()
        // One with a button stays until a command gets through, another app is the one controlled, or it's
        // dismissed: fixing it means a trip to System Settings and back, which took longer than the 30 s it had.
        guard settings == nil else { return }
        playbackProblemTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { self?.dismissPlaybackProblem() }
        }
    }

    func dismissPlaybackProblem() {
        playbackProblemTask?.cancel()
        playbackProblem = nil
        playbackProblemSettings = nil
    }
    /// The mic is off (a player is reporting the track, listening is paused, or the Mac this one defers to has it).
    private(set) var micSuspended = false

    // MARK: Pause and the Mac this one defers to

    /// What the Mac this one defers to is doing, from its messages.
    struct RemoteNowPlaying: Equatable {
        var host: String
        /// nil while it's still identifying.
        var track: Track?
        var updatedAt: Date

        /// Heartbeats come every 30s while it has audio; a minute and a half of silence means it's gone.
        func isCurrent(at now: Date) -> Bool { now.timeIntervalSince(updatedAt) < 90 }
    }

    private(set) var remote: RemoteNowPlaying?
    /// Listening paused by hand (menu, Listening control or API). Saved, so it lasts through relaunches and
    /// updates: only resuming by hand ends it; the auto-pause wake signals never do.
    var pausedManually = false {
        didSet {
            guard pausedManually != oldValue else { return }
            save(pausedManually, "pausedManually")
            note(pausedManually ? "Listening paused" : "Listening resumed")
            // Muting here ends Listen Here: this Mac goes back to giving way to the other one.
            if pausedManually, overridingPeer {
                overridingPeer = false
                if peerHasControl { note("Giving way to \(remote.map { Self.shown($0.host) } ?? "the other Mac") again") }
            }
            updateCapture()
        }
    }
    /// Listen and update the display here even though the Mac this one defers to is playing. Lasts until it goes
    /// quiet.
    private(set) var overridingPeer = false

    /// The other Mac's current play and when this Mac first heard of it, so its history row keeps one start time.
    @ObservationIgnored private var remotePlay: (host: String, track: Track, startedAt: Date)?
    /// What each other ThUNER says it defers to, by host, from their messages.
    private(set) var peersDeferTo: [String: String] = [:]
    /// A copy from before "Defer to" that was a secondary Mac: it defers to the first old-style primary it hears.
    @ObservationIgnored private var migratingSecondary = false
    /// This Mac's names, as other ThUNERs may give them: computer name, then host name.
    private static let myNames = [MacName.computer, MacName.local].compactMap { $0 }

    /// Who this Mac gives way to right now: the Mac whose stream it plays, else the one chosen in Settings.
    var deferral: Deferral {
        let streaming = streamSource.isEmpty || streamSource == Self.streamThisMac ? nil : streamSource
        return Deferral.resolve(chosen: deferTo, streamingFrom: streaming, me: Self.myNames, peersDeferTo: peersDeferTo)
    }
    @ObservationIgnored private var lastDeferral = Deferral.none

    /// Whether another ThUNER says it defers to this Mac (so picking it here would make them give way to each other).
    func defersToThisMac(_ host: String) -> Bool {
        guard let theirs = peersDeferTo.first(where: { Deferral.sameMac($0.key, host) })?.value else { return false }
        return Self.myNames.contains { Deferral.sameMac($0, theirs) }
    }

    /// The Mac this one defers to is playing, so this one stays out of the way: mic off, no pushes.
    var peerHasControl: Bool {
        guard let target = deferral.target, !overridingPeer, let remote, Deferral.sameMac(remote.host, target) else { return false }
        return remote.isCurrent(at: Date())
    }

    /// The Mac to defer to changed (the setting, a stream, or the other Mac's own setting): forget the old one's
    /// activity and say so.
    private func deferralChanged() {
        let now = deferral
        guard now != lastDeferral else { return }
        let before = lastDeferral
        lastDeferral = now
        if let target = now.target, before.target.map({ !Deferral.sameMac($0, target) }) ?? true {
            arbiter.primaryWentIdle()
            if let remote, !Deferral.sameMac(remote.host, target) { self.remote = nil }
            note("Deferring to \(Self.shown(target))\(now.viaStream ? " (playing its stream)" : "")")
        } else if now.target == nil, before.target != nil {
            arbiter.primaryWentIdle()
            remote = nil
            note(now.mutual ? "\(now.mutualWith ?? "The other Mac") also defers to this Mac; not deferring to it"
                            : "Not deferring to another Mac")
        }
        arbiter.role = now.target == nil ? .primary : .secondary
        updateCapture()
    }

    enum MicOffReason: Equatable {
        /// Microphone listening is switched off altogether.
        case disabled
        case player(String)
        case paused
        /// Paused itself after this many minutes of silence; wakes when something plays.
        case autoPaused(Int)
        case peer(String)
        /// A player stopped; the mic waits to be asked back on.
        case afterPlayer(String)

        var isPlayer: Bool { if case .player = self { true } else { false } }
    }

    var micOffReason: MicOffReason? {
        if !micEnabled { return .disabled }
        if pausedManually { return .paused }
        if autoPaused { return .autoPaused(Int(autoPauseMinutes)) }
        if peerHasControl, let remote { return .peer(remote.host) }
        if let player = activePlayer { return .player(player.name) }
        if let held = heldAfterPlayer { return .afterPlayer(held) }
        return nil
    }

    /// What the panel and floating cover show: the other Mac's track while it has control. When it goes quiet (the
    /// gap between a record's tracks, its end), its last track stays up rather than something this Mac showed
    /// before it coming back, until this Mac has something newer of its own.
    var shownTrack: Track? {
        if peerHasControl, let track = remote?.track { return track }
        if let last = remoteLastTrack, localDisplayedAt < last.at, activePlayer == nil, machine.state == .idle { return last.track }
        return machine.displayed
    }

    /// What the Share menu sends for the song on screen (panel ⋯, right-click on the cover or floating cover).
    var shareMessage: String? { shownTrack.map(ShareText.message(for:)) }

    /// The last track the Mac this one defers to reported, and when, for `shownTrack` after it goes quiet. Saved,
    /// so after a relaunch the panel shows the most recent cover from either Mac, not always this Mac's own.
    private var remoteLastTrack: (track: Track, at: Date)? {
        didSet {
            if let remoteLastTrack, let data = try? JSONEncoder().encode(remoteLastTrack.track) {
                defaults.set(data, forKey: "remoteLastTrack")
                defaults.set(remoteLastTrack.at, forKey: "remoteLastTrackAt")
            }
        }
    }
    /// When this Mac's own displayed track last changed (checked each tick), so a track that hasn't played here
    /// for a while doesn't take the screen back from the other Mac's. Saved alongside the track.
    private var localDisplayedAt = Date.distantPast {
        didSet { defaults.set(localDisplayedAt, forKey: "localDisplayedAt") }
    }
    @ObservationIgnored private var lastLocalDisplayed: Track?

    /// Pause or resume. Resuming from an auto-pause just wakes it (it isn't a pause you chose).
    func togglePause() {
        if autoPaused {
            wake("Resumed")
        } else if heldAfterPlayer != nil, !pausedManually {
            listenAfterPlayer()
        } else {
            if pausedManually { heldAfterPlayer = nil }
            pausedManually.toggle()
        }
    }

    /// Turns the mic back on after a player stopped.
    func listenAfterPlayer() {
        guard heldAfterPlayer != nil else { return }
        heldAfterPlayer = nil
        note("Mic back on for Shazam")
        updateCapture()
    }

    // MARK: Auto-pause

    // MARK: System Audio apps

    /// With System Audio as the input: everything, only the chosen apps, or everything except them.
    var systemAudioMode: SystemAudioTap.Mode {
        didSet { save(systemAudioMode.rawValue, "systemAudioMode"); restartIfSystemAudio() }
    }
    /// The chosen apps for System Audio.
    var systemAudioApps: [AudioDevices.AudioApp] {
        didSet {
            if let data = try? JSONEncoder().encode(systemAudioApps) { defaults.set(data, forKey: "systemAudioApps") }
            restartIfSystemAudio()
        }
    }
    /// Apps that have played sound lately, newest first: suggestions for the System Audio app list.
    private(set) var recentAudioApps: [AudioDevices.AudioApp] = []
    @ObservationIgnored private var lastRecentAppsCheck = Date.distantPast
    /// Shown instead of an error while a filtered System Audio capture waits for its apps to play.
    private(set) var captureNotice: String?

    var usingSystemAudio: Bool { inputDeviceUID == SystemAudioTap.uid }

    /// System Audio has no noise floor (nothing playing is exact zero), so the slider, set for a turntable's surface
    /// noise or a room, doesn't apply: anything above this counts as music, however low the player's volume.
    static let systemAudioThresholdDB: Double = -70
    /// What counts as silence for the current input.
    var silenceThresholdDB: Double { usingSystemAudio ? Self.systemAudioThresholdDB : thresholdDB }

    /// "System Audio", "System Audio · Firefox", "System Audio · 2 apps", "System Audio · all but Zoom".
    var systemAudioLabel: String {
        let names = systemAudioApps.map(\.name)
        switch systemAudioMode {
        case .all: return SystemAudioTap.name
        case .only:
            if names.isEmpty { return "\(SystemAudioTap.name) · no apps chosen" }
            return "\(SystemAudioTap.name) · " + (names.count == 1 ? names[0] : "\(names.count) apps")
        case .except:
            if names.isEmpty { return SystemAudioTap.name }
            return "\(SystemAudioTap.name) · all but " + (names.count == 1 ? names[0] : "\(names.count) apps")
        }
    }

    func toggleSystemAudioApp(_ app: AudioDevices.AudioApp) {
        if let i = systemAudioApps.firstIndex(of: app) { systemAudioApps.remove(at: i) } else { systemAudioApps.append(app) }
    }

    private func restartIfSystemAudio() {
        if usingSystemAudio { restartCapture() }
    }

    /// Notes which apps are playing sound, for the suggestions under System Audio in Settings, so only while System
    /// Audio is the input. Not cheap: Core Audio takes 30-50 ms to answer, and every 3 s all day it was most of
    /// what ThUNER did while idle.
    private func noteRecentAudioApps(at now: Date) {
        guard usingSystemAudio, now.timeIntervalSince(lastRecentAppsCheck) >= 3 else { return }
        lastRecentAppsCheck = now
        queryPlayingProcesses { [weak self] pids in
            guard let self else { return }
            var recent = recentAudioApps
            for pid in pids {
                guard let app = AudioDevices.owningApp(of: pid) else { continue }
                recent.removeAll { $0.bundleID == app.bundleID }
                recent.insert(app, at: 0)
            }
            recent = Array(recent.prefix(12))
            if recent != recentAudioApps {
                recentAudioApps = recent
                if let data = try? JSONEncoder().encode(recent) { defaults.set(data, forKey: "recentAudioApps") }
            }
        }
    }

    /// Asking Core Audio which processes are playing can take most of a second while audio is running (it waits on
    /// coreaudiod), so it's asked on a queue of its own: on the main thread it froze the meters every few seconds.
    /// A query already under way makes the next one wait its turn, unless `always` is set.
    nonisolated private static let audioProcessQueue = DispatchQueue(label: "com.idallas.thuner.audio-processes", qos: .utility)
    @ObservationIgnored private var audioProcessQueryRunning = false

    private func queryPlayingProcesses(always: Bool = false, _ done: @escaping @MainActor (Set<pid_t>) -> Void) {
        guard always || !audioProcessQueryRunning else { return }
        audioProcessQueryRunning = true
        Self.audioProcessQueue.async { [weak self] in
            let pids = AudioDevices.processesPlayingAudio()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.audioProcessQueryRunning = false
                    done(pids)
                }
            }
        }
    }

    /// Listen with a microphone or input at all. Off means Shazam is never used and the mic is never touched
    /// (or asked for): ThUNER follows Apple Music and Spotify (and the Mac it defers to) only.
    var micEnabled: Bool {
        didSet {
            guard micEnabled != oldValue else { return }
            save(micEnabled, "micEnabled")
            note(micEnabled ? "Microphone listening on" : "Microphone listening off: following Apple Music and Spotify only")
            if micEnabled, onboardingComplete { listeningStarted = false; startListening() }
            updateCapture()
        }
    }

    /// Pause listening after this many minutes with nothing heard and nothing playing (0 = never).
    var autoPauseMinutes: Double {
        didSet {
            save(autoPauseMinutes, "autoPauseMinutes")
            lastActivity = Date()
            if autoPauseMinutes == 0, autoPaused { wake("Auto-pause turned off") }
        }
    }
    /// Paused itself after a stretch of silence. Not saved: a relaunch starts listening again.
    private(set) var autoPaused = false
    @ObservationIgnored private var lastActivity = Date()
    @ObservationIgnored private var lastOutputCheck = Date.distantPast
    /// Apps already sending audio when ThUNER paused (SoundSource, SonoBus, a calls helper...): they don't
    /// count as "started playing" unless they stop and start again.
    @ObservationIgnored private var alreadyPlaying = Set<pid_t>()
    /// Apps that started sending audio during the pause, and when.
    @ObservationIgnored private var startedPlaying: [pid_t: Date] = [:]

    /// Ends an auto-pause, if there is one. Called by the wake signals: a player starting, any app playing
    /// sound, the panel opening, the Listening control. Nothing that just means "you're at the Mac".
    func wake(_ reason: String) {
        lastActivity = Date()
        guard autoPaused else { return }
        autoPaused = false
        note("\(reason): listening again")
        updateCapture()
    }

    private func checkAutoPause(at now: Date) {
        // Activity means music actually identified (or a player, or the Mac it defers to playing). Noise over the
        // threshold that never matches doesn't count, or a loud room would keep the mic on, and Shazam busy,
        // all night.
        if machine.state == .playing || activePlayer != nil || peerHasControl || pausedManually {
            lastActivity = now
        }
        if autoPaused {
            // Some app started playing sound (checked every couple of seconds; nothing is listened to).
            // An app started playing sound and kept it up for 5 seconds (alert sounds are too short to count).
            if now.timeIntervalSince(lastOutputCheck) >= 1 {
                lastOutputCheck = now
                queryPlayingProcesses { [weak self] playing in
                    guard let self, autoPaused else { return }
                    let now = Date()
                    alreadyPlaying.formIntersection(playing)  // stopped, so starting again would count
                    startedPlaying = startedPlaying.filter { playing.contains($0.key) }
                    for pid in playing.subtracting(alreadyPlaying) where startedPlaying[pid] == nil { startedPlaying[pid] = now }
                    if let (pid, _) = startedPlaying.first(where: { now.timeIntervalSince($0.value) >= 5 }) {
                        let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "An app"
                        wake("\(name) started playing")
                    }
                }
            }
            return
        }
        guard autoPauseMinutes > 0, micOffReason == nil,
              now.timeIntervalSince(lastActivity) >= autoPauseMinutes * 60 else { return }
        autoPaused = true
        alreadyPlaying = []
        startedPlaying = [:]
        queryPlayingProcesses(always: true) { [weak self] playing in
            guard let self else { return }
            alreadyPlaying = playing
            // A check that answered first may have taken these for apps that just started.
            startedPlaying = startedPlaying.filter { !playing.contains($0.key) }
        }
        note("Nothing identified for \(Int(autoPauseMinutes)) minutes; pausing until something plays")
        updateCapture()
    }

    func listenHereAnyway() {
        overridingPeer = true
        note("Listening here even though \(remote.map { Self.shown($0.host) } ?? "the other Mac") is playing")
        updateCapture()
    }

    private func canPush(at now: Date) -> Bool {
        overridingPeer || arbiter.mayPush(at: now)
    }

    /// Turns the mic on or off to match `micOffReason`.
    private func updateCapture() {
        if Demo.isOn { return }
        let shouldBeOff = micOffReason != nil
        if shouldBeOff, !micSuspended {
            micSuspended = true
            // Whatever the mic confirmed before it went off isn't playing here any more.
            if activePlayer == nil { deferredPush = nil }
            capture.stop()
            gate.reset()
            levelDB = -160
            perform(machine.audioStopped(at: Date()))
        } else if !shouldBeOff, micSuspended {
            micSuspended = false
            restartCapture()
        }
    }

    enum ShazamStatus { case unknown, ok, serviceNotEnabled }

    private(set) var tuneshineHealth: TuneshineDisplay.Health?
    private(set) var checkingTuneshine = false
    private(set) var shazamStatus = ShazamStatus.unknown
    var micStatus: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }
    /// Something in the Status section needs attention.
    var hasPermissionProblem: Bool {
        (micEnabled && micDenied) || tuneshineHealth == .localNetworkDenied || shazamStatus == .serviceNotEnabled
    }

    /// Every play from every source, newest last. Persisted to Application Support/Thuner/history.json.
    private(set) var history = PlayHistory()

    /// ListenBrainz-style services (ListenBrainz, Maloja, Koito, multi-scrobbler), persisted in UserDefaults;
    /// their tokens are in the Keychain.
    private(set) var listenBrainzConfigs: [ListenBrainzService.Config] = []
    @ObservationIgnored private var listenBrainzServices: [UUID: ListenBrainzService] = [:]
    /// Plays waiting to be sent, per service id.
    private(set) var pendingScrobbles: [String: Int] = [:]
    /// Whether any service is connected and switched on, so there's somewhere to scrobble to.
    private(set) var hasScrobbleService = false

    private(set) var lastFMUser: String?
    private(set) var lastFMHasCredentials = false
    private(set) var lastFMAwaitingApproval = false
    private(set) var lastFMPending = 0
    private(set) var lastFMError: String?

    var gateOpen: Bool { gate.isOpen }
    var arbiterAllowsPush: Bool { canPush(at: Date()) }
    /// Devices for the menu's picker: everything not hidden, plus the selected one even if it is.
    var menuDevices: [AudioInputDevice] {
        devices.filter { !hiddenInputUIDs.contains($0.uid) || $0.uid == inputDeviceUID }
    }

    func setInput(_ device: AudioInputDevice, visible: Bool) {
        if visible { hiddenInputUIDs.remove(device.uid) } else { hiddenInputUIDs.insert(device.uid) }
    }

    var selectedDevice: AudioInputDevice? {
        devices.first { $0.uid == inputDeviceUID }
    }

    // MARK: Input names

    /// Names given to inputs ("Turntable" for an interface's 3–4), by `deviceUID#firstChannel` (0 for a mono or
    /// stereo device). Over SSH: `defaults write com.idallas.thuner inputNames -dict-add '<uid>#2' Turntable`.
    var inputNames: [String: String] {
        didSet {
            save(inputNames, "inputNames")
            // Other Macs see the name as the stream's source.
            if streamSharing { restartCapture() }
        }
    }

    /// A boost for each input's stream, in dB (`StreamGain`: up to +18, softly limited under full scale), by the
    /// same key as `inputNames`: a turntable at line level comes in 10–12 dB below mastered music. Only what's
    /// shared gets louder, not what ThUNER listens to. Over SSH:
    /// `defaults write com.idallas.thuner streamGains -dict-add '<uid>#2' -float 12`.
    var streamGains: [String: Double] {
        didSet {
            save(streamGains, "streamGains")
            applyStreamGain()
        }
    }

    /// The selected input's stream gain (0 for System Audio or no input).
    var streamGainDB: Double {
        get { selectedDevice.map { streamGains[Self.inputKey($0, first: firstChannel)] ?? 0 } ?? 0 }
        set {
            guard let device = selectedDevice else { return }
            let value = min(max(newValue.rounded(), 0), StreamGain.maxDB)
            streamGains[Self.inputKey(device, first: firstChannel)] = value == 0 ? nil : value
        }
    }

    private func applyStreamGain() {
        streamSender.gainDB = streamGainDB
        streamSender.gateDB = silenceThresholdDB
    }

    private static func inputKey(_ device: AudioInputDevice, first: Int) -> String {
        "\(device.uid)#\(device.inputChannels <= 2 ? 0 : first)"
    }

    func inputName(_ device: AudioInputDevice, first: Int) -> String? {
        inputNames[Self.inputKey(device, first: first)].flatMap { $0.isEmpty ? nil : $0 }
    }

    func setInputName(_ name: String, for device: AudioInputDevice, first: Int) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        inputNames[Self.inputKey(device, first: first)] = trimmed.isEmpty ? nil : trimmed
    }

    /// The selected input's name, if it has one.
    var selectedInputName: String? {
        selectedDevice.flatMap { inputName($0, first: firstChannel) }
    }

    /// How another Mac's name is shown. `open Thuner.app --args -peerDisplayName "Mac mini"` shows every other
    /// Mac under that name instead, for screenshots that shouldn't carry real machine names. Display only:
    /// settings and connections use the real names.
    /// The IPv4 address of another ThUNER (a name from `otherThuners`), for its HTTP API.
    func addressOfThuner(_ host: String) -> String? {
        guard var address = peers.address(ofHost: host) else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buffer)
    }

    nonisolated static func shown(_ host: String) -> String {
        guard host != streamThisMac,
              let alias = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["peerDisplayName"] as? String,
              !alias.isEmpty else { return host }
        return alias
    }

    /// A channel pair for pickers: its name with the channels ("Turntable (3–4)"), or the plain label.
    func pairLabel(_ device: AudioInputDevice, _ pair: (first: Int, label: String)) -> String {
        guard let name = inputName(device, first: pair.first) else { return pair.label }
        let numbers = pair.first + 1 < device.inputChannels ? "\(pair.first + 1)–\(pair.first + 2)" : "\(pair.first + 1)"
        return "\(name) (\(numbers))"
    }

    /// A device for the input picker: a mono or stereo device's own name, or its given one with it.
    func deviceLabel(_ device: AudioInputDevice) -> String {
        guard device.inputChannels <= 2, let name = inputName(device, first: 0) else { return device.name }
        return "\(name) (\(device.name))"
    }

    // MARK: Internals

    private var gate: LevelGate
    private var arbiter: PushArbiter
    private let capture = AudioCapture()
    private let matcher = Matcher()
    private let peers = PeerLink()
    private var display: CoverDisplay { TuneshineDisplay(host: effectiveTuneshineHost ?? "") }
    private let tuneshineBrowser = TuneshineBrowser()
    private var ticker: Timer?
    @ObservationIgnored private var floatingCover: FloatingCoverController?
    private let players = PlayerMonitor()
    private let nowPlaying = NowPlayingHelper()
    /// Set when something outside the Shazam state machine left a cover up (a player stopped, or the cover
    /// restored at launch): clear it after the same silence delay as Shazam unless something takes over.
    private var clearAfterQuietSince: Date?
    /// A push that failed, to try again shortly.
    private var pushRetry: (track: Track, attempt: Int, at: Date)?
    /// A clear that failed, to try again shortly.
    private var clearRetry: (attempt: Int, at: Date)?
    private let lastFM = LastFM()
    private var scrobbles = ScrobbleTracker()
    private var lastFlushAttempt = Date.distantPast
    /// The current play's scrobble, if it came due while scrobbling was off or not connected yet.
    private var missedScrobble: ScrobbleTracker.Action?
    private var lastHeartbeat = Date.distantPast
    private var lastUILevelUpdate = Date.distantPast
    private let defaults = UserDefaults.standard
    private let logger = ThunerLogger("app")

    init() {
        let d = UserDefaults.standard
        let threshold = d.object(forKey: "thresholdDB") as? Double ?? -45
        inputDeviceUID = d.string(forKey: "inputDeviceUID")
        firstChannel = d.integer(forKey: "firstChannel")
        thresholdDB = threshold
        // "Defer to" replaced the turntable/secondary role. A turntable Mac defers to no one; a secondary one
        // defers to the first turntable Mac it hears from (`migratingSecondary`). New copies start with no one.
        let legacyRole = d.string(forKey: "role")
        let savedDeferTo = d.string(forKey: "deferTo")
        deferTo = savedDeferTo.flatMap { $0.isEmpty ? nil : $0 }
        idleImageMinutes = d.object(forKey: "idleImageMinutes") as? Double ?? 5
        tuneshineHost = d.string(forKey: "tuneshineHost") ?? ""
        scrobblingEnabled = d.bool(forKey: "scrobblingEnabled")
        radioMode = d.bool(forKey: "radioMode")
        notifyTrackChanges = d.bool(forKey: "notifyTrackChanges")
        if let off = d.stringArray(forKey: "notificationSourcesOff") {
            notificationSources = SourceSwitches(off: Set(off), on: Set(d.stringArray(forKey: "notificationSourcesOn") ?? []))
        }
        scrobbleRoutes = SourceRoutes(plist: d.dictionary(forKey: "scrobbleRoutes") as? [String: [String]] ?? [:])
        scrobbleSources = SourceSwitches(off: Set(d.stringArray(forKey: "scrobbleSourcesOff") ?? []),
                                         on: Set(d.stringArray(forKey: "scrobbleSourcesOn") ?? []))
        // Copies set up before the tour existed have settings already; don't greet them.
        onboardingComplete = d.bool(forKey: "onboardingComplete")
            || ["role", "inputDeviceUID", "lastDisplayed", "scrobblingEnabled"].contains { d.object(forKey: $0) != nil }
        webDisplayEnabled = d.object(forKey: "webDisplayEnabled") as? Bool ?? true
        // "This Mac only" used to be a switch of its own.
        webDisplayReach = d.string(forKey: "webDisplayReach").flatMap(WebDisplayServer.Reach.init(rawValue:))
            ?? (d.bool(forKey: "webDisplayLocalOnly") ? .thisMac : .localNetwork)
        twistCommandoEnabled = d.object(forKey: "twistCommandoEnabled") as? Bool ?? true
        micEnabled = d.object(forKey: "micEnabled") as? Bool ?? true
        let paused = d.bool(forKey: "pausedManually")
        pausedManually = paused
        // Paused when it quit: start with the mic off rather than turn it on for a moment at launch.
        micSuspended = paused
        systemAudioMode = SystemAudioTap.Mode(rawValue: d.string(forKey: "systemAudioMode") ?? "") ?? .all
        systemAudioApps = d.data(forKey: "systemAudioApps").flatMap { try? JSONDecoder().decode([AudioDevices.AudioApp].self, from: $0) } ?? []
        recentAudioApps = d.data(forKey: "recentAudioApps").flatMap { try? JSONDecoder().decode([AudioDevices.AudioApp].self, from: $0) } ?? []
        // On by default for a room mic; off for a turntable Mac set up before "Defer to" (its line-in isn't a
        // privacy concern, and headless it would rarely see a wake signal). "role" is only read now, for this.
        autoPauseMinutes = d.object(forKey: "autoPauseMinutes") as? Double ?? (legacyRole == "primary" ? 0 : 30)
        let savedToken = d.string(forKey: "apiToken") ?? ""
        let token = savedToken.isEmpty ? Self.makeToken() : savedToken
        if savedToken.isEmpty { d.set(token, forKey: "apiToken") }
        apiToken = token
        if let data = d.data(forKey: "listenBrainzServices"),
           let configs = try? JSONDecoder().decode([ListenBrainzService.Config].self, from: data) {
            listenBrainzConfigs = configs
            for config in configs { listenBrainzServices[config.id] = ListenBrainzService(config: config) }
        }
        showFloatingCover = d.bool(forKey: "showFloatingCover")
        panelPinned = d.bool(forKey: "panelPinned")
        floatingCoverDims = d.object(forKey: "floatingCoverDims") as? Bool ?? true
        lastShownTrack = d.data(forKey: "floatingCoverTrack").flatMap { try? JSONDecoder().decode(Track.self, from: $0) }
        animateMenuBarIcon = d.object(forKey: "animateMenuBarIcon") as? Bool ?? true
        hiddenInputUIDs = Set(d.stringArray(forKey: "hiddenInputUIDs") ?? [])
        skipDuplicateScrobbles = d.object(forKey: "skipDuplicateScrobbles") as? Bool ?? true
        if let data = try? Data(contentsOf: Self.historyURL) {
            if let saved = try? JSONDecoder().decode(PlayHistory.self, from: data) {
                history = saved
            } else {
                // Don't let the next save overwrite a history we couldn't read; keep it to recover by hand.
                let aside = Self.historyURL.deletingLastPathComponent()
                    .appendingPathComponent("history-unreadable-\(Int(Date().timeIntervalSince1970)).json")
                try? FileManager.default.moveItem(at: Self.historyURL, to: aside)
            }
        }
        if let data = try? Data(contentsOf: Self.streamLogURL) {
            do {
                streamLog = try JSONDecoder().decode(StreamLog.self, from: data)
            } catch {
                // As with History: keep a log we couldn't read rather than let the next save replace it.
                logger.error("Couldn't read the stream log: \(error)")
                let aside = Self.streamLogURL.deletingLastPathComponent()
                    .appendingPathComponent("stream-log-unreadable-\(Int(Date().timeIntervalSince1970)).json")
                try? FileManager.default.moveItem(at: Self.streamLogURL, to: aside)
            }
        }
        streamSharing = d.bool(forKey: "streamSharing")
        streamSource = d.string(forKey: "streamSource") ?? ""
        if let source = d.string(forKey: "streamSource"), !source.isEmpty, d.string(forKey: "lastStreamSource") == nil {
            d.set(source, forKey: "lastStreamSource")
        }
        streamMethod = StreamMethod(rawValue: d.string(forKey: "streamMethod") ?? "") ?? .resilient
        streamMarginMs = d.object(forKey: "streamMarginMs") as? Double ?? 2
        streamRawMarginMs = d.object(forKey: "streamRawMarginMs") as? Double ?? 5
        streamBufferAdapt = BufferAdapt(rawValue: d.string(forKey: "streamBufferAdapt") ?? "") ?? .adaptive
        streamOutputUID = d.string(forKey: "streamOutputUID")
        streamOutputChannel = d.integer(forKey: "streamOutputChannel")
        inputNames = d.dictionary(forKey: "inputNames") as? [String: String] ?? [:]
        streamGains = (d.dictionary(forKey: "streamGains") ?? [:]).compactMapValues { ($0 as? NSNumber)?.doubleValue }
        // Set over SSH on a headless Mac (`defaults write com.idallas.thuner streamPassword …`): move it into the
        // Keychain and out of the readable preferences.
        if let typed = d.string(forKey: "streamPassword") {
            if typed.isEmpty { Keychain.delete(account: "stream-password") } else { Keychain.write(typed, account: "stream-password") }
            d.removeObject(forKey: "streamPassword")
        }
        streamPassword = Keychain.read(String.self, account: "stream-password") ?? ""
        useAppleMusic = d.object(forKey: "useAppleMusic") as? Bool ?? true
        useSpotify = d.object(forKey: "useSpotify") as? Bool ?? true
        useWebScrobbler = d.object(forKey: "useWebScrobbler") as? Bool ?? true
        useNowPlaying = d.object(forKey: "useNowPlaying") as? Bool ?? true
        askBeforeMicAfterPlayer = d.object(forKey: "askBeforeMicAfterPlayer") as? Bool ?? true
        gate = LevelGate(thresholdDB: d.string(forKey: "inputDeviceUID") == SystemAudioTap.uid ? Self.systemAudioThresholdDB : threshold)
        arbiter = PushArbiter(role: .primary)
        if savedDeferTo == nil {
            if onboardingComplete, legacyRole != "primary" {
                migratingSecondary = true
            } else {
                d.set("", forKey: "deferTo")
            }
        }
        applyTiming()

        // What this Mac showed when it quit, back on screen (no push: a Tuneshine kept showing it). Saved on its own,
        // so it doesn't need a Tuneshine; copies from before that was saved fall back to the Tuneshine's.
        let shown = d.object(forKey: "localDisplayed") != nil ? d.data(forKey: "localDisplayed") : d.data(forKey: "lastDisplayed")
        if let data = shown, let track = try? JSONDecoder().decode(Track.self, from: data) {
            machine.displayedExternally(track)
            logger.notice("Restored last cover: \(track.displayName)")
            clearAfterQuietSince = Date()
            // Restoring it isn't showing it anew: keep when it was really shown (below), so the other Mac's more
            // recent track wins until something plays here.
            lastLocalDisplayed = track
        }
        // Even with nothing to show (cleared after a quiet spell), or this Mac's last play would count as never
        // and the other Mac's last cover would come back however old it was.
        localDisplayedAt = d.object(forKey: "localDisplayedAt") as? Date ?? Date.distantPast
        if let data = d.data(forKey: "remoteLastTrack"), let track = try? JSONDecoder().decode(Track.self, from: data),
           let at = d.object(forKey: "remoteLastTrackAt") as? Date {
            remoteLastTrack = (track, at)
            if localDisplayedAt < at { logger.notice("Restored \(deferTo ?? "the other Mac")'s last cover: \(track.displayName)") }
        }

        devices = AudioDevices.inputDevices()
        AudioDevices.observeDeviceListChanges { [weak self] in
            MainActor.assumeIsolated { self?.devicesChanged() }
        }

        capture.onLevel = { [weak self] db in
            DispatchQueue.main.async { self?.ingest(levelDB: db) }
        }
        capture.onInterrupted = { [weak self] in
            MainActor.assumeIsolated {
                self?.note("Audio input changed; restarting capture")
                self?.restartCapture()
            }
        }

        peers.onMessage = { [weak self] message in
            MainActor.assumeIsolated { self?.received(message) }
        }
        peers.onAddressesChanged = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let receiver = self.streamReceiver, self.streamSource != Self.streamThisMac else { return }
                receiver.setSourceAddresses(self.peers.addresses(ofHost: self.streamSource))
            }
        }
        peers.onPeersChanged = { [weak self] hosts in
            MainActor.assumeIsolated { self?.otherThuners = hosts }
        }

        passwordWatcher = d.observe(\.streamPassword, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.adoptTypedPassword() } }
        }

        capture.streamSink = streamSender
        streamSender.sharing = streamSharing
        applyStreamGain()
        streamCipher = StreamCipher(password: streamPassword)
        streamSender.cipher = streamCipher
        // A stream request from an address we don't know may be a known Mac with a new lease (seen 2026-11-16: the
        // router stopped answering renewals and a listening Mac's Ethernet moved to another address): look again, as a
        // peer message from it would, rather than ignoring the listener until its next peer message.
        streamSender.isKnownPeer = { [weak self] address in
            MainActor.assumeIsolated {
                guard let self else { return false }
                if self.peers.isKnownPeer(address) { return true }
                if !PeerLink.isOwnAddress(address) { self.peers.refreshAddresses() }
                return false
            }
        }
        streamSender.onListenersChanged = { [weak self] hosts in
            MainActor.assumeIsolated {
                guard let self, hosts != self.streamListeners else { return }
                for host in Set(hosts).subtracting(self.streamListeners) { self.note("\(Self.shown(host)) is listening to this Mac") }
                self.streamListeners = hosts
            }
        }
        outputDevices = AudioDevices.outputDevices()

        players.onChange = { [weak self] _ in self?.playerChanged() }
        players.playerArtwork = { [weak self] source in
            let data = source == .nowPlaying ? self?.players.nowPlayingArtwork : await PlayerControl.currentArtwork(source)
            guard let data,
                  let name = await Task.detached(operation: { LocalArtwork.save(data) }).value else { return nil }
            self?.logger.notice("Cover from \(source.rawValue) itself (not in Apple's catalogue search)")
            return self?.localArtworkURL(name)
        }
        if !Demo.isOn { players.start() }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateControllablePlayer() }
            }
        }
        nowPlaying.onReport = { [weak self] report in
            guard let self else { return }
            let commands = report.commands.map(Set.init)
            if commands != nowPlayingCommands { nowPlayingCommands = commands }
            players.receivedNowPlaying(report)
        }
        PlayerControl.remote = { [weak self] command in self?.nowPlaying.send(command) ?? false }
        if useNowPlaying, !Demo.isOn { nowPlaying.start() }

        tuneshineBrowser.onChange = { [weak self] in
            guard let self else { return }
            let wasAutomaticAndMissing = tuneshineHost.isEmpty && discoveredTuneshines.isEmpty
            discoveredTuneshines = tuneshineBrowser.devices
            if wasAutomaticAndMissing, !discoveredTuneshines.isEmpty {
                Task { await self.checkTuneshine() }
            }
        }

        ticker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }

        applyFloatingCover()
        if Demo.isOn {
            stageDemo()
            // Only on this Mac (loopback and notifications), under the demo's own app id: for trying consumers.
            if twistCommandoEnabled { applug.start() }
            return
        }
        Task { await refreshLastFMStatus() }
        if onboardingComplete {
            startNetwork()
            startListeningAfterPlayerCheck()
        }
    }

    /// Demo mode (`Demo`): a made-up history and stream sessions, and a made-up record playing, confirmed by two
    /// made-up Shazam matches the way a real one is. Nothing is listened to, sent or saved anywhere but the demo
    /// copy's own folder.
    private func stageDemo() {
        let now = Date()
        history = Demo.history(now: now)
        onboardingComplete = true
        // A morning's activity, as the log would have it.
        func line(_ minutesAgo: Double, _ category: String, _ text: String) {
            let date = now.addingTimeInterval(-minutesAgo * 60)
            ActivityStore.shared.add(.activity, category: category, message: text, date: date)
            log.insert(LogEntry(date: date, text: text), at: 0)
        }
        line(60 * 5, "players", "Bandcamp: Ada Varga – Grass Under Snow")
        line(60 * 5 - 3, "lastfm", "Scrobbled Ada Varga – Grass Under Snow to Last.fm")
        line(60 * 3, "players", "Spotify: Okafor & the Lanterns – Sodium Light")
        line(60 * 3 - 3, "lastfm", "Not scrobbling Okafor & the Lanterns – Sodium Light: already on Last.fm")
        line(75, "players", "Apple Music: Juniper Hale – Static Bloom")
        line(66, "players", "Apple Music stopped; the mic stays off until you click Listen")
        line(19, "app", "Listening to Living room")
        line(18.5, "match", "Match: The Marlow Quartet – Night Ferry at 0:21 of 5:12")
        line(18.3, "match", "Match: The Marlow Quartet – Night Ferry at 0:35 of 5:12")
        line(18.3, "app", "Showing The Marlow Quartet – Night Ferry")
        line(13, "lastfm", "Scrobbled The Marlow Quartet – Night Ferry to Last.fm")
        line(9, "app", "A short gap: new track? Asking again in 10 s")
        line(8.6, "app", "Showing The Marlow Quartet – Breakwater")
        line(3, "lastfm", "Last.fm didn't answer; The Marlow Quartet – Breakwater is queued")
        line(0.8, "app", "A short gap: new track? Asking again in 10 s")
        line(0.5, "match", "Match: The Marlow Quartet – Harbour Lights at 0:10 of 4:08")
        let track = Demo.track(Demo.playing)
        _ = machine.audioStarted(at: now.addingTimeInterval(-40))
        let first = MatchObservation(track: track, offset: 10, observedAt: now.addingTimeInterval(-30))
        _ = machine.handle(.match(first), at: first.observedAt)
        let second = MatchObservation(track: track, offset: 24, observedAt: now.addingTimeInterval(-16))
        line(0.27, "match", "Match: The Marlow Quartet – Harbour Lights at 0:24 of 4:08")
        perform(machine.handle(.match(second), at: second.observedAt))
        levelDB = -18
    }

    /// Asks the players what's already playing before the mic starts, so a track playing at launch is followed
    /// straight away instead of the mic listening (and Shazam guessing) until its next change. Never waits more
    /// than 3 seconds.
    private func startListeningAfterPlayerCheck() {
        var started = false
        let start = { [weak self] in
            guard !started else { return }
            started = true
            self?.startListening()
        }
        Task { [weak self] in
            await self?.players.checkWhatsPlaying()
            start()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { start() }
    }

    /// Asks for the microphone if needed and starts listening. The tour calls this from its Listening step.
    func startListening() {
        guard micEnabled, !listeningStarted else { return }
        listeningStarted = true
        requestMicAndStart()
    }
    @ObservationIgnored private var listeningStarted = false

    /// Starts everything that touches the local network (and so triggers macOS's Local Network prompt):
    /// finding the Tuneshine and other ThUNERs, and the web display. The tour calls this from its Display step.
    func startNetwork() {
        guard !networkStarted else { return }
        networkStarted = true
        connectAPI()
        if twistCommandoEnabled { applug.start() }
        peers.start()
        streamSender.start()
        applyStreamReceiver()
        tuneshineBrowser.start()
        if webDisplayEnabled { startWebDisplay() }
        Task {
            try? await Task.sleep(for: .seconds(5))
            await checkTuneshine()
        }
    }

    /// The tour is done (or skipped): make sure everything's running.
    func finishOnboarding() {
        onboardingComplete = true
        startListening()
        startNetwork()
    }

    // MARK: User actions

    func identifyNow() {
        perform(machine.requestQuery(at: Date()))
    }

    @ObservationIgnored private var displayQueue: Task<Void, Never>?
    @ObservationIgnored private var displayRequests = 0

    /// Tuneshine pushes and clears go one at a time, in order, and one replaced by a newer request before it
    /// started is dropped. Sent side by side, the first could land last: KCRW sends a song's title with the show's
    /// picture and its own cover a moment later, and the device was still fetching the show's picture when the
    /// cover arrived, so it ended up showing the picture.
    private func enqueueDisplay(_ work: @escaping @MainActor () async -> Void) {
        displayRequests += 1
        let request = displayRequests
        let previous = displayQueue
        displayQueue = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, request == displayRequests else { return }
            await work()
        }
    }

    /// Remove whatever Thuner put on the Tuneshine (for when it's stuck), like the "Clear Tuneshine" shortcut.
    func clearDisplay(attempt: Int = 1) {
        clearRetry = nil
        machine.displayCleared()
        let display = display
        enqueueDisplay { [self] in
            do {
                try await display.showIdle()
                saveConfirmedDisplay(nil)
                note("Cleared the Tuneshine")
            } catch {
                // Retry unless something new has gone up since.
                if attempt < 3, machine.displayed == nil {
                    note("Tuneshine clear failed (\(error.localizedDescription)); retrying in 20s")
                    clearRetry = (attempt + 1, Date().addingTimeInterval(20))
                } else {
                    note("Tuneshine clear failed: \(error.localizedDescription)")
                }
                await checkTuneshine()
            }
        }
    }

    func refreshDevices() {
        devices = AudioDevices.inputDevices()
    }

    // MARK: Capture

    private func requestMicAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            restartCapture()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.micDenied = !granted
                    self?.micAuthorized = granted
                    if granted { self?.restartCapture() }
                }
            }
        default:
            micDenied = true
            note("Microphone access denied. Allow ThUNER in System Settings → Privacy & Security → Microphone.")
        }
    }

    @ObservationIgnored private var recentRestarts: [Date] = []
    /// The chosen input wasn't there when capture last started.
    @ObservationIgnored private var inputMissing = false
    /// The chosen input device's name when it was last there (`inputDeviceName`).
    @ObservationIgnored private var lastInputDeviceName = UserDefaults.standard.string(forKey: "inputDeviceName")
    @ObservationIgnored private var lastMissingCheck = Date.distantPast
    /// The device list last changed (a missing input is looked for during the minute after).
    @ObservationIgnored private var devicesChangedAt = Date.distantPast
    @ObservationIgnored private var restartScheduled = false

    private func restartCapture() {
        guard !micDenied, !micSuspended else { return }
        // Never spin: if restarts pile up (more than 5 in 10 seconds), wait a few seconds before the next one.
        let now = Date()
        recentRestarts = recentRestarts.filter { now.timeIntervalSince($0) < 10 }
        if recentRestarts.count >= 5 {
            guard !restartScheduled else { return }
            restartScheduled = true
            note("Audio input keeps changing; waiting 5s before restarting")
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self else { return }
                restartScheduled = false
                recentRestarts.removeAll()
                restartCapture()
            }
            return
        }
        recentRestarts.append(now)
        inputMissing = false
        let config = AudioCapture.Config(deviceUID: inputDeviceUID, firstChannel: firstChannel, channelCount: 2,
                                         systemAudioMode: systemAudioMode,
                                         systemAudioApps: Set(systemAudioApps.map(\.bundleID)),
                                         streamFrames: streamSharing ? 128 : nil,
                                         sourceName: selectedInputName)
        do {
            try capture.start(config)
            captureError = nil
            captureNotice = nil
            // Remembered for when it's gone: the panel names it rather than showing its UID.
            if !usingSystemAudio, let name = capture.activeDeviceName, name != lastInputDeviceName {
                lastInputDeviceName = name
                save(name, "inputDeviceName")
            }
            let name = selectedInputName.map { "\($0) (\(capture.activeDeviceName ?? "input"))" }
            note("Listening to \(usingSystemAudio ? systemAudioLabel : name ?? capture.activeDeviceName ?? "default input")")
        } catch AudioCapture.CaptureError.waitingForApps {
            captureError = nil
            captureNotice = "Waiting for \(systemAudioApps.map(\.name).joined(separator: " or ")) to play"
            note(captureNotice!)
        } catch AudioCapture.CaptureError.deviceNotFound {
            // Unplugged or switched off (a display's mic with another display connected, an interface that's off):
            // not an error, and capture starts again when it's back (devicesChanged, checkMissingInput).
            inputMissing = true
            captureError = nil
            captureNotice = "\(missingInputName) isn't connected; ThUNER listens again when it's back"
            note("\(missingInputName) isn't connected; waiting for it")
        } catch {
            captureError = error.localizedDescription
            captureNotice = nil
            note("Capture failed: \(error.localizedDescription)")
        }
        gate.reset()
        silentSince = Date()
        perform(machine.audioStopped(at: Date()))
    }

    // MARK: Streaming

    /// Starts (or restarts, with the current settings) listening to `streamSource`, or stops.
    private func applyStreamReceiver() {
        endStreamSession()
        // Cleared once found (a receiver is made) or listening stops; set again below while still looking.
        if streamSource.isEmpty || peers.address(ofHost: streamSource) != nil || streamSource == Self.streamThisMac {
            streamLookingSince = nil
        }
        streamReceiver?.stop()
        streamReceiver = nil
        updateLevelPolling()
        streamStats = nil
        streamSenderStatus = nil
        streamProblem = nil
        guard networkStarted, !streamSource.isEmpty else { return }
        rebindStreamOutputIfNeeded()
        let address: sockaddr_in
        if streamSource == Self.streamThisMac {
            address = UDP.loopback
        } else if let ip = peers.address(ofHost: streamSource) {
            address = UDP.address(ip, port: StreamWire.port)
        } else {
            // Not found yet; `otherThuners` changing tries again. After a while, say it plainly (another network,
            // the other Mac asleep or off) rather than looking forever.
            streamProblem = "Looking for \(Self.shown(streamSource))…"
            if streamLookingSince == nil { streamLookingSince = Date() }
            return
        }
        let settings = AudioStreamReceiver.Settings(method: streamMethod, marginMs: streamMethodMarginMs,
                                                    adapt: streamBufferAdapt, outputUID: streamOutputUID,
                                                    outputName: streamOutputName,
                                                    outputChannel: streamOutputUID == nil ? 0 : streamOutputChannel)
        let receiver = AudioStreamReceiver(source: address, host: streamSource, settings: settings, cipher: streamCipher)
        receiver.onChange = { [weak self, weak receiver] in
            MainActor.assumeIsolated {
                guard let self, let receiver, receiver === self.streamReceiver else { return }
                self.streamSenderStatus = receiver.status
                self.refreshStreamLink()
                let other = Self.shown(receiver.status?.host ?? self.streamSource)
                self.streamProblem = receiver.error ?? {
                    switch receiver.status?.password {
                    case .needed: return "\(other) has a stream password, and this Mac's is missing or different"
                    case .notSet: return "\(other) has no stream password; clear this Mac's to listen"
                    case nil: return receiver.status?.sharing == false ? "\(other) isn't sharing its input" : nil
                    }
                }()
            }
        }
        streamReceiver = receiver
        if streamSource != Self.streamThisMac { receiver.setSourceAddresses(peers.addresses(ofHost: streamSource)) }
        receiver.start()
        beginStreamSession()
        updateLevelPolling()
        streamProblem = receiver.error
        note("Listening to \(Self.shown(streamSource))'s stream (\(streamMethod.rawValue))")
    }

    // MARK: Stream sessions

    private func beginStreamSession() {
        let now = Date()
        if let earlier = streamLog.resumable(source: streamSource, method: streamMethod, at: now) {
            streamRecorder = StreamSessionRecorder(continuing: earlier)
        } else {
            streamRecorder = StreamSessionRecorder(session: StreamSession(source: streamSource, method: streamMethod, started: now))
        }
        streamSession = streamRecorder?.snapshot
    }

    private func endStreamSession() {
        guard let recorder = streamRecorder else { return }
        streamRecorder = nil
        streamSession = nil
        streamLog.save(recorder.snapshot)
        saveStreamLog()
    }

    /// Ends the session in progress and starts a fresh one (the Stream window's New Session).
    func startNewStreamSession() {
        guard let recorder = streamRecorder else { return }
        streamLog.save(recorder.snapshot)
        saveStreamLog()
        streamRecorder = StreamSessionRecorder(session: StreamSession(source: streamSource, method: streamMethod, started: Date()))
        streamSession = streamRecorder?.snapshot
    }

    func clearStreamLog() {
        streamLog.sessions.removeAll { $0.id != streamSession?.id }
        saveStreamLog()
    }

    /// Once a second while listening.
    private func recordStreamSession(at now: Date) {
        guard var recorder = streamRecorder, let receiver = streamReceiver,
              now.timeIntervalSince(lastStreamRecord) >= 1 else { return }
        lastStreamRecord = now
        let resends = receiver.resendStats
        let latency = receiver.latency
        // Quiet for long enough, and audio again: that's the next session.
        if recorder.isOver(at: now), receiver.stats?.playing == true {
            streamLog.save(recorder.snapshot)
            recorder = StreamSessionRecorder(session: StreamSession(source: streamSource, method: streamMethod, started: now))
            logger.info("Stream session ended after \(Int(StreamLog.continueWithin / 60)) quiet minutes; a new one starts now")
        }
        recorder.record(StreamSample(stats: receiver.stats, latencyMs: latency?.totalMs,
                                     resendsRequested: resends.requested, resendsRecovered: resends.recovered,
                                     outputBufferMs: latency?.outputBufferMs ?? 0), at: now)
        streamRecorder = recorder
        let snapshot = recorder.snapshot
        // Shown every few seconds, not every second: each change re-lays out the Stream window, graph and all.
        if streamSession?.id != snapshot.id || now.timeIntervalSince(lastStreamSessionShown) >= 5 {
            lastStreamSessionShown = now
            streamSession = snapshot
        }
        if now.timeIntervalSince(lastStreamLogSave) >= 60, snapshot.playingSeconds > 0 {
            lastStreamLogSave = now
            streamLog.save(snapshot)
            saveStreamLog()
        }
    }

    /// Writes the session in progress straight away (quitting).
    func saveStreamSessionNow() {
        if let recorder = streamRecorder { streamLog.save(recorder.snapshot) }
        guard let data = try? JSONEncoder().encode(streamLog) else { return }
        Self.historyQueue.sync {
            try? FileManager.default.createDirectory(at: Self.streamLogURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.streamLogURL, options: .atomic)
        }
    }

    nonisolated private static var streamLogURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("\(Demo.folderName)/stream-log.json")
    }

    private func saveStreamLog() {
        let snapshot = streamLog
        Self.historyQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: Self.streamLogURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.streamLogURL, options: .atomic)
        }
    }

    /// Lost packets asked for again, how many came back in time, and how many were given up on (resilient only).
    var streamResends: (requested: Int, recovered: Int, abandoned: Int)? {
        guard streamMethod == .resilient else { return nil }
        return streamReceiver?.resendStats
    }

    /// The stream's live numbers, for the meters (read often; not observed).
    func streamReading() -> (stats: PlayoutStats, latency: AudioStreamReceiver.Latency?)? {
        guard let receiver = streamReceiver, let stats = receiver.stats else { return nil }
        return (stats, receiver.latency)
    }

    func refreshOutputDevices() {
        outputDevices = AudioDevices.outputDevices()
    }

    private func devicesChanged() {
        devicesChangedAt = Date()
        let wasMissing = inputMissing || captureError != nil
        refreshDevices()
        // The stream's output back under a new UID (a driver update): play to it.
        if streamReceiver != nil, rebindStreamOutputIfNeeded() { applyStreamReceiver() }
        // The chosen device came back (USB interface replugged, etc.).
        if wasMissing, let uid = inputDeviceUID, devices.contains(where: { $0.uid == uid }) {
            inputMissing = false
            if micSuspended { clearMissingInput() } else { restartCapture() }
        }
    }

    /// An interface switched back on (the MOTU M4) can be announced before its inputs are ready, so it isn't an
    /// input yet when the device list changes and nothing announces it again: while the chosen one is missing, look
    /// every 5 seconds for a minute after each change to the device list (never while nothing changes).
    private func checkMissingInput(at now: Date) {
        guard inputMissing, now.timeIntervalSince(devicesChangedAt) <= 60, now.timeIntervalSince(lastMissingCheck) >= 5,
              let uid = inputDeviceUID else { return }
        lastMissingCheck = now
        guard AudioDevices.hardwareInputDevices().contains(where: { $0.uid == uid }) else { return }
        note("The input is back")
        refreshDevices()
        inputMissing = false
        // With the mic off on purpose, just clear the error: turning it back on starts capture anyway.
        if micSuspended { clearMissingInput() } else { restartCapture() }
    }

    private func clearMissingInput() {
        captureError = nil
        captureNotice = nil
    }

    /// The chosen input's name while it's missing: the name given to it, else the device's as last seen.
    private var missingInputName: String {
        let uid = inputDeviceUID ?? ""
        let given = [firstChannel, 0].lazy.compactMap { self.inputNames["\(uid)#\($0)"] }.first { !$0.isEmpty }
        // A USB device's UID names it: "AppleUSBAudioEngine:Apple Inc.:Studio Display:…" → "Studio Display".
        let parts = uid.split(separator: ":")
        let fromUID = uid.hasPrefix("AppleUSBAudioEngine:") && parts.count > 2 ? String(parts[2]) : nil
        return given ?? lastInputDeviceName ?? fromUID ?? "The chosen input"
    }

    private func ingest(levelDB db: Double) {
        let now = Date()
        smoothedLevelDB = smoothedLevelDB * 0.85 + db * 0.15
        if now.timeIntervalSince(lastUILevelUpdate) > 0.1 {
            levelDB = db
            lastUILevelUpdate = now
            controls.refreshInputLevel()
        }
        // Sound again after the stream paused for silence: resume at once, not after the gate's attack time, or
        // the start of the record goes missing on the other Mac.
        if streamSender.idle, db >= silenceThresholdDB {
            streamSender.idle = false
            // Count silence again from now: a lone pop that never opens the gate mustn't keep the stream awake.
            silentSince = Date()
        }
        // A brief dip below the threshold while the gate stays open: likely the gap between two tracks.
        if gate.isOpen, micOffReason == nil {
            if db < silenceThresholdDB {
                if quietSince == nil { quietSince = now }
            } else if let since = quietSince {
                quietSince = nil
                if now.timeIntervalSince(since) >= Self.trackGap { perform(machine.gapEnded(at: now)) }
            }
        } else {
            quietSince = nil
        }
        switch gate.feed(levelDB: db, at: now) {
        case .opened:
            silentSince = nil
            note("Audio detected")
            lastHeartbeat = now
            peers.send(.active, defersTo: deferTo, nowPlaying: nil)
            perform(machine.audioStarted(at: now))
        case .closed:
            silentSince = now
            note("Silence")
            if activePlayer == nil { peers.send(.idle, defersTo: deferTo, nowPlaying: nil) }
            deferredPush = nil
            perform(machine.audioStopped(at: now))
        case nil:
            break
        }
    }

    /// Near-silence this long, short of the gate closing, counts as a gap between tracks.
    private static let trackGap: TimeInterval = 0.8
    @ObservationIgnored private var quietSince: Date?

    // MARK: State machine plumbing

    private func checkLocalNetwork() {
        let blocked = UDP.unreachableSinceDate.map { peers.lastHeard.timeIntervalSince($0) > 1 } ?? false
        guard blocked != localNetworkBlocked else { return }
        localNetworkBlocked = blocked
        if blocked { note("macOS is blocking ThUNER from the local network (other Macs are heard but can't be reached). Relaunch ThUNER to fix it") }
        else { note("The local network is reachable again") }
    }

    /// Quits and opens this copy of ThUNER again, once this one has gone. Settings and the listening pause are
    /// saved as they change, so it comes back as it was.
    func relaunch() {
        let script = "while /bin/kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, Bundle.main.bundlePath]
        do {
            try process.run()
            UserDefaults.standard.set(true, forKey: AppWindows.relaunchingKey)
            NSApp.terminate(nil)
        } catch {
            note("Couldn't relaunch: \(error.localizedDescription)")
        }
    }

    /// How this Mac reaches the stream's source (the source says how it reaches this one, in its status).
    private(set) var streamThisLink: StreamWire.Link?
    private var streamLinkCheckedAt = Date.distantPast

    private func refreshStreamLink(force: Bool = true) {
        guard let receiver = streamReceiver, streamSource != Self.streamThisMac else {
            streamThisLink = nil
            return
        }
        guard force || Date().timeIntervalSince(streamLinkCheckedAt) >= 30 else { return }
        streamLinkCheckedAt = Date()
        let link = NetworkLink.toward(receiver.sourceIP)
        if link != streamThisLink { streamThisLink = link }
    }

    /// Which Macs in the stream are on Wi-Fi, for the Stream window and Settings: raw can't cope with it, and
    /// resilient needs a much bigger buffer (AWDL's ~90 ms pauses, stalls of a few hundred ms).
    var streamWiFiNote: String? {
        guard streamReceiver != nil, streamSource != Self.streamThisMac else { return nil }
        var onWiFi: [String] = []
        if streamSenderStatus?.link == .wifi { onWiFi.append(Self.shown(streamSource)) }
        if streamThisLink == .wifi { onWiFi.append("this Mac") }
        guard !onWiFi.isEmpty else { return nil }
        let who = onWiFi.count == 2 ? "Both Macs are" : "\(onWiFi[0].prefix(1).uppercased() + onWiFi[0].dropFirst()) is"
        switch streamMethod {
        case .raw:
            return "\(who) on Wi-Fi. Raw needs Ethernet at both ends: on Wi-Fi, packets often arrive late, and each one is a dropout. Resilient rides them out."
        case .resilient:
            return "\(who) on Wi-Fi, so the buffer needs to be bigger (often 100–250 ms), with an occasional glitch. Ethernet for the Mac sharing its input keeps it to a few ms."
        }
    }

    private func tick() {
        let now = Date()
        refreshStreamLink(force: false)
        if streamReceiver == nil, let since = streamLookingSince, now.timeIntervalSince(since) >= 30,
           !streamSource.isEmpty, streamSource != Self.streamThisMac {
            let away = "\(Self.shown(streamSource)) isn't on this network"
            if streamProblem != away { streamProblem = away }
        }
        // Only write the machine back when the tick changed it: every write redraws whatever shows it.
        var ticked = machine
        let actions = ticked.tick(at: now)
        if ticked != machine { machine = ticked }
        perform(actions)
        if let r = remote, !r.isCurrent(at: now) {
            remote = nil
            overridingPeer = false
            note("Lost touch with \(Self.shown(r.host)); listening here again")
        }
        checkAutoPause(at: now)
        checkMissingInput(at: now)
        checkLocalNetwork()
        players.expireBrowser(at: now)
        noteRecentAudioApps(at: now)
        // Players changing and apps opening or quitting update it straight away; this catches the rest (what's
        // shown changing). It asks macOS about running apps, so not twice a second.
        if now.timeIntervalSince(lastControllableCheck) >= 5 {
            lastControllableCheck = now
            updateControllablePlayer()
        }
        if streamSharing, !streamSender.idle, let since = silentSince, now.timeIntervalSince(since) > Self.streamIdleAfter {
            streamSender.idle = true
        }
        let quiet = streamReceiver?.isQuiet ?? false
        if quiet != streamQuiet { streamQuiet = quiet }
        recordStreamSession(at: now)
        if let receiver = streamReceiver {
            let stats = receiver.stats
            if stats != streamStats { streamStats = stats }
            if let stats, now.timeIntervalSince(lastStreamLog) >= 10 {
                lastStreamLog = now
                logger.notice("Stream \(stats.method.rawValue): \(stats.playing ? "playing" : "waiting"), buffer \(String(format: "%.2f", stats.bufferedMs))/\(String(format: "%.2f", stats.targetMs)) ms, jitter \(String(format: "%.2f", stats.jitterMs)) ms, drift \(String(format: "%+.1f", stats.driftPPM)) ppm, \(stats.received) received, \(stats.lost) lost, \(stats.late) late, \(stats.underruns) dropouts, \(stats.adjustments) corrections")
            }
        }
        updateCapture()
        updater.installPendingUpdateIfQuiet(isQuiet: activePlayer == nil && machine.state == .idle)
        updateFloatingCoverDimming(at: now)
        stepIconLevel(at: now)
        let shown = webNowPlaying
        if webDisplayEnabled { webDisplay.update(shown) }
        // The widget reads /now.json; tell it to when what's shown changes.
        if shown != lastWidgetState {
            lastWidgetState = shown
            WidgetCenter.shared.reloadAllTimelines()
        }
        controls.refresh(at: now)

        if let track = deferredPush, canPush(at: now) {
            deferredPush = nil
            // Only if it's still what's playing here; otherwise it's stale (the player stopped, the record changed).
            if isPlayingHere(track) {
                note("\(lastDeferral.target.map(Self.shown) ?? "The other Mac") has gone quiet; taking over the display")
                push(track)
            }
        }

        // Every ThUNER speaks up as soon as it hears audio, not just once a track is confirmed, so a Mac deferring
        // to it doesn't race it to the display while it's still identifying.
        if machine.state != .idle || activePlayer != nil, now.timeIntervalSince(lastHeartbeat) > 30 {
            lastHeartbeat = now
            peers.send(.active, defersTo: deferTo, nowPlaying: activePlayer.map(sharedTrack) ?? machine.current?.track)
        }
        deferralChanged()

        if let stopped = clearAfterQuietSince, activePlayer == nil {
            if machine.state == .playing {
                clearAfterQuietSince = nil  // Shazam confirmed something; its own silence timer takes over.
            } else if machine.state == .identifying {
                clearAfterQuietSince = now  // There's audio; count the delay from when it goes quiet.
            } else if let delay = machine.timing.idleImageDelay, now.timeIntervalSince(stopped) >= delay {
                clearAfterQuietSince = nil
                if machine.displayed != nil, canPush(at: now) {
                    note("Nothing playing for a while; clearing the Tuneshine")
                    clearDisplay()
                }
            }
        }

        if let retry = clearRetry, now >= retry.at {
            clearRetry = nil
            if machine.displayed == nil { clearDisplay(attempt: retry.attempt) }
        }

        if let retry = pushRetry, now >= retry.at {
            pushRetry = nil
            if let shown = machine.displayed, shown.isSameSong(as: retry.track), canPush(at: now) {
                push(retry.track, attempt: retry.attempt)
            }
        }

        let confirmed: MatchObservation?
        if let player = activePlayer, player.notMusic {
            confirmed = nil
        } else if let player = activePlayer {
            // Spotify reports its position; for Music, count the track as starting when the notification came.
            confirmed = MatchObservation(track: player.track, offset: player.position ?? 0, observedAt: player.receivedAt)
        } else {
            confirmed = machine.state == .playing ? machine.current : nil
        }
        let scrobbleActions = scrobbles.update(
            confirmed: confirmed,
            // A talk show ends the last song's play rather than letting it run on.
            audible: (activePlayer != nil && activePlayer?.notMusic != true) || machine.state != .idle, at: now)
        for action in scrobbleActions {
            if case .nowPlaying(let track) = action, let play = scrobbles.play {
                let source: PlayHistory.Source = switch activePlayer?.source {
                case .appleMusic: .appleMusic
                case .spotify: .spotify
                case .browser: .browser
                case .nowPlaying: .nowPlaying
                case nil: .shazam
                }
                history.record(track, startedAt: play.startedAt, source: source, host: activePlayer?.site)
                saveHistory()
            }
            handleScrobble(action, at: now)
        }
        if pendingScrobbles.values.contains(where: { $0 > 0 }), now.timeIntervalSince(lastFlushAttempt) > 300 {
            lastFlushAttempt = now
            Task { await flushScrobbles() }
        }
    }

    /// What to tell the other Macs is playing: they put it in their history, so not a talk show.
    private func sharedTrack(_ player: PlayerMonitor.Snapshot) -> Track? {
        player.notMusic ? nil : player.track
    }

    private func isPlayingHere(_ track: Track) -> Bool {
        if let player = activePlayer { return player.track.isSameSong(as: track) }
        return machine.state == .playing && machine.current?.track.isSameSong(as: track) == true
    }

    /// What the web display shows: the same track as the panel, including the other Mac's.
    @ObservationIgnored private var lastWidgetState: WebDisplayServer.NowPlaying?

    private var webNowPlaying: WebDisplayServer.NowPlaying {
        var now = WebDisplayServer.NowPlaying()
        let track = shownTrack
        now.title = track?.title
        now.artist = track?.artist
        now.album = track?.album
        now.artwork = track?.artworkURL?.absoluteString
        if peerHasControl {
            now.state = remote?.track == nil ? "identifying" : "playing"
            now.source = remote.map { "On \($0.host)" }
        } else if let player = activePlayer {
            now.state = "playing"
            now.source = player.name
        } else {
            now.state = switch machine.state {
            case .idle: "idle"
            case .identifying: "identifying"
            case .playing: "playing"
            }
            now.source = machine.state == .playing ? "Identified by Shazam" : nil
        }
        if let player = controllablePlayer {
            now.player = player.source.rawValue
            now.paused = !player.isPlaying
        }
        return now
    }

    // MARK: Controls (Applug, HTTP API)

    /// ThUNER's controls, shared by every adapter (Applug, the HTTP API).
    @ObservationIgnored private(set) lazy var controls = ControlSurface(model: self)

    /// ThUNER's controls for other apps on this Mac (Applug).
    private func makeApplug() -> ApplugProvider {
        controls.refresh()
        let states = controls.states
        func media(_ state: ControlSurface.State?) -> Media? {
            guard let m = state?.media else { return nil }
            return Media(title: m.title, artist: m.artist, album: m.album, source: m.source,
                         artworkURL: m.artworkURL?.absoluteString, playing: m.playing,
                         duration: m.duration, position: m.position(at: Date()))
        }
        let provider = ApplugProvider(name: "ThUNER", controls: controls.definitions.map { definition in
            let state = states[definition.id]
            let kind: Control.Kind = if definition.meterChannels != nil { .meter } else {
                switch definition.kind {
                case .level: .level
                case .toggle: .toggle
                case .button: .button
                }
            }
            return Control(id: definition.id, name: definition.name, kind: kind,
                           value: kind == .meter ? nil : state?.value, text: state?.text, on: state?.on,
                           group: definition.group, channels: definition.meterChannels, readOnly: definition.readOnly,
                           media: media(state))
        })
        provider.onWatchedMetersChange = { [weak self] meters in
            self?.logger.notice("Meters wanted: \(meters.sorted().joined(separator: ", "))")
            self?.updateLevelPolling()
        }
        provider.onTurn = { [weak self] turn in
            if let value = turn.value { self?.controls.turn(turn.id, to: value) }
        }
        provider.onPress = { [weak self] press in
            if press.down { self?.controls.press(press.id) }
        }
        provider.onConsumersChange = { [weak self, weak provider] consumers in
            guard let self else { return }
            let twist = consumers.first { $0.app.hasPrefix("com.twistcommando.") }
            let wasTwist = twistCommandoVersion != nil
            twistCommandoVersion = twist.map { $0.version ?? "" }
            if twist != nil, !wasTwist { note("Connected to Twist Commando") }
            let names = consumers.map { [$0.name, $0.version].compactMap { $0 }.joined(separator: " ") }
            for name in Set(names).subtracting(controlConsumers) where !name.hasPrefix("Twist Commando") {
                note("\(name) is using ThUNER's controls")
            }
            controlConsumers = names
            // The position in `nowPlaying`'s media was right when it was set; a consumer that just connected got
            // that old one, so send it again as of now.
            provider?.setMedia("nowPlaying", media(controls.states["nowPlaying"]))
        }
        controls.observers.append { [weak provider] id, state in
            guard let provider else { return }
            if provider.controls.first(where: { $0.id == id })?.kind == .meter { return }
            provider.set(id, value: state.value, text: state.text, on: state.on)
            if state.text == nil { provider.clearText(id) }
            if id == "nowPlaying" { provider.setMedia(id, media(state)) }
        }
        return provider
    }

    /// Hooks the HTTP API up to the controls: their definitions and live state, the token, and actions.
    private func connectAPI() {
        controls.refresh()
        webDisplay.setToken(apiToken)
        webDisplay.setControls(controls.definitions.map {
            WebDisplayServer.ControlInfo(definition: $0, state: controls.states[$0.id] ?? .init())
        })
        let server = webDisplay
        controls.observers.append { id, state in server.controlChanged(id, state) }
        webDisplay.onWebScrobbler = { [weak self] event in
            MainActor.assumeIsolated { self?.players.receivedWebScrobbler(event) }
        }
        webDisplay.onAction = { [weak self] id, action in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch action {
                case .turn(let value): self.controls.turn(id, to: value)
                case .press: self.controls.press(id)
                case .set(let on): self.controls.set(id, on: on)
                }
            }
        }
    }

    /// Sets the Tuneshine's brightness, coalescing a fast knob turn into one request every so often.
    func setTuneshineBrightness(_ percent: Int) {
        tuneshineBrightness = percent
        brightnessWrite?.cancel()
        let display = TuneshineDisplay(host: effectiveTuneshineHost ?? "")
        let work = DispatchWorkItem { Task { try? await display.setBrightness(percent) } }
        brightnessWrite = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// The shown track for `nowPlaying`'s media: playing while a source is (a player, Shazam, the Mac this one
    /// defers to), paused while its cover just stays up.
    func shownMedia(_ track: Track) -> ControlSurface.Media {
        let source = shownSource
        let startedAt = scrobbles.play.flatMap { $0.track.isSameSong(as: track) ? $0.startedAt : nil }
        let art = track.artworkURL.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
        return ControlSurface.Media(title: track.title, artist: track.artist, album: track.album, source: source?.name,
                                    artworkURL: art, playing: source != nil, duration: track.duration, startedAt: startedAt)
    }

    /// How far through the current track (0–1), when its start and length are known.
    func nowPlayingProgress(at now: Date) -> Double? {
        guard let track = shownTrack, let play = scrobbles.play, play.track.isSameSong(as: track),
              let duration = track.duration, duration > 0 else { return nil }
        return max(now.timeIntervalSince(play.startedAt) / duration, 0)
    }

    // MARK: Menu bar meter

    /// Points the menu bar meter's needle, every clock tick (0.5 s). The needle is a layer that glides there over
    /// the next 0.5 s, drawn by the window server: swapping the icon's image instead (as this did, stepping a tick
    /// at a time) made macOS redraw the icon's copy on every other display's menu bar, about 17 ms of main
    /// thread per change.
    private func stepIconLevel(at now: Date) {
        let playing = activePlayer != nil || machine.state == .playing
        guard animateMenuBarIcon, playing else {
            if iconMetering { iconMetering = false }
            return
        }
        let target: Double
        if micSuspended {
            // Mic is off (a player reports the track): a slow made-up rhythm instead.
            let t = now.timeIntervalSince1970
            target = 0.55 + 0.22 * sin(t * 0.7) + 0.14 * sin(t * 1.9 + 1) + 0.09 * sin(t * 4.3 + 2)
        } else {
            // From just above the silence threshold to 30 dB over it.
            target = (smoothedLevelDB - silenceThresholdDB) / 30
        }
        // At most a third of the scale per tick, so it sways rather than jumps.
        let clamped = min(max(target, 0), 1)
        let next = iconMetering ? iconMeter + min(max(clamped - iconMeter, -0.34), 0.34) : clamped
        if next != iconMeter { iconMeter = next }
        if !iconMetering { iconMetering = true }
    }

    // MARK: Spotify / Apple Music

    private func follows(_ source: PlayerMonitor.Source) -> Bool {
        switch source {
        case .appleMusic: useAppleMusic
        case .spotify: useSpotify
        case .browser: useWebScrobbler
        case .nowPlaying: useNowPlaying
        }
    }

    private func playerChanged() {
        defer { updateControllablePlayer() }
        let enabled = players.latest.values.filter {
            $0.isPlaying && follows($0.source)
        }
        var playing = enabled.max { $0.receivedAt < $1.receivedAt }
        // The same song from Web Scrobbler and Now Playing: Web Scrobbler knows the site and cleans up the names.
        if let p = playing, p.source == .nowPlaying,
           let site = enabled.first(where: { $0.source == .browser && $0.track.isSameSong(as: p.track) }) {
            playing = site
        }
        let previous = activePlayer
        let wasActive = previous != nil
        activePlayer = playing

        guard let playing else {
            if wasActive {
                clearAfterQuietSince = Date()
                if askBeforeMicAfterPlayer, micEnabled, let stopped = previous {
                    heldAfterPlayer = stopped.name
                    note("\(stopped.name) stopped; mic stays off until you ask")
                } else {
                    note("Player stopped; mic back on for Shazam")
                }
            }
            updateCapture()
            return
        }
        clearAfterQuietSince = nil
        heldAfterPlayer = nil
        if autoPaused { wake("\(playing.name) started playing") }
        if !wasActive { note("Using \(playing.name) instead of Shazam; mic off") }
        updateCapture()
        // The same song again, unless the player's own cover changed (it lagged behind the title).
        if let shown = machine.displayed, shown.isSameSong(as: playing.track),
           !playing.artworkFromPlayer || playing.track.artworkURL == nil || shown.artworkURL == playing.track.artworkURL { return }

        machine.displayedExternally(playing.track)
        guard playing.track.artworkURL != nil else {
            note("\(playing.name): \(playing.track.displayName) (no artwork found, display unchanged)")
            return
        }
        if canPush(at: Date()) {
            push(playing.track)
        } else {
            deferredPush = playing.track
            note("\(playing.track.displayName) on \(playing.name), but \(lastDeferral.target.map(Self.shown) ?? "the other Mac") has the display")
        }
    }

    // MARK: Status checks

    func checkTuneshine() async {
        guard let host = effectiveTuneshineHost else {
            tuneshineHealth = .unreachable("No Tuneshine found on the network yet")
            return
        }
        checkingTuneshine = true
        let health = await TuneshineDisplay(host: host).health()
        checkingTuneshine = false
        if health != tuneshineHealth {
            switch health {
            case .ok(let name, let firmware): note("Tuneshine \(name) reachable (firmware \(firmware))")
            case .localNetworkDenied: note("macOS is blocking ThUNER from the local network (Privacy & Security → Local Network)")
            case .unreachable(let reason): note("Tuneshine unreachable: \(reason)")
            }
        }
        tuneshineHealth = health
        if case .ok = health { tuneshineBrightness = await TuneshineDisplay(host: host).brightness() }
    }

    func openPrivacySettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Last.fm

    func setLastFMCredentials(apiKey: String, secret: String) {
        let credentials = LastFM.Credentials(
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            secret: secret.trimmingCharacters(in: .whitespacesAndNewlines))
        Task {
            await lastFM.setCredentials(credentials)
            await refreshLastFMStatus()
        }
    }

    /// Opens Last.fm in the browser to approve Thuner; then call `finishLastFMConnect()`.
    func beginLastFMConnect() {
        Task {
            do {
                let url = try await lastFM.beginAuth()
                lastFMAwaitingApproval = true
                lastFMError = nil
                NSWorkspace.shared.open(url)
            } catch {
                lastFMError = error.localizedDescription
            }
        }
    }

    func finishLastFMConnect() {
        Task {
            do {
                let session = try await lastFM.finishAuth()
                lastFMAwaitingApproval = false
                lastFMError = nil
                note("Connected to Last.fm as \(session.username)")
            } catch {
                lastFMError = "\(error.localizedDescription). Approve ThUNER on the Last.fm page first."
            }
            await refreshLastFMStatus()
            catchUpScrobbling()
        }
    }

    func disconnectLastFM() {
        Task {
            await lastFM.disconnect()
            await refreshLastFMStatus()
        }
    }

    private func refreshLastFMStatus() async {
        lastFMUser = await lastFM.session?.username
        lastFMHasCredentials = await lastFM.credentials != nil
        lastFMPending = await lastFM.pendingCount
        await refreshScrobbleStatus()
    }

    // MARK: Scrobbling (all services)

    /// Every service that's connected and switched on.
    private func activeScrobbleServices() async -> [any ScrobbleService] {
        var services: [any ScrobbleService] = []
        if await lastFM.isConnected { services.append(lastFM) }
        for config in listenBrainzConfigs where config.enabled {
            if let service = listenBrainzServices[config.id], await service.isConnected { services.append(service) }
        }
        return services
    }

    private func refreshScrobbleStatus() async {
        var pending: [String: Int] = [:]
        pending[lastFM.id] = await lastFM.pendingCount
        for (id, service) in listenBrainzServices { pending[id.uuidString] = await service.pendingCount }
        pendingScrobbles = pending
        hasScrobbleService = !(await activeScrobbleServices()).isEmpty
    }

    /// Scrobbling was just turned on or a service connected: send "now playing" for the current track, plus
    /// its scrobble if that already came due.
    private func catchUpScrobbling() {
        let now = Date()
        guard let play = scrobbles.play else { return }
        let missed = missedScrobble
        handleScrobble(.nowPlaying(play.track), at: now)
        if let missed, case .scrobble(let track, _) = missed, track.isSameSong(as: play.track) {
            handleScrobble(missed, at: now)
        } else if play.scrobbled {
            // Already scrobbled to the services that were connected then; send it to any that weren't. Services
            // that have it are skipped by the per-service history check.
            handleScrobble(.scrobble(play.track, startedAt: play.startedAt), at: now)
        }
    }

    private func handleScrobble(_ action: ScrobbleTracker.Action, at now: Date) {
        if case .nowPlaying = action { missedScrobble = nil }
        // Radio mode: plays still go in the history, but nothing goes to the services, not even now playing.
        guard !radioMode else {
            if case .scrobble(let track, let startedAt) = action { announceScrobble(track, startedAt: startedAt, to: [], paused: true) }
            return
        }
        guard scrobblingEnabled, hasScrobbleService else {
            if case .scrobble(let track, let startedAt) = action {
                missedScrobble = action
                // Not set up here: the other Macs can send it to theirs.
                announceScrobble(track, startedAt: startedAt, to: [])
            }
            return
        }
        // A source switched off: in the history, nothing to the services, and the other Macs don't relay it
        // either (that's what "never scrobble KCRW" means). Kept as missed, so switching the source on mid-track
        // still sends this one.
        let source = scrobbleSource(of: action)
        if let source, !scrobbleSources.allows(source) {
            if case .scrobble(let track, let startedAt) = action {
                missedScrobble = action
                note("Not scrobbling \(track.displayName): \(source) is switched off")
                announceScrobble(track, startedAt: startedAt, to: [], paused: true)
            }
            return
        }
        // A Mac deferring to another can hear its music, so it stays quiet while that Mac is active.
        // Plays reported by Spotify/Music on this Mac are real regardless.
        guard activePlayer != nil || canPush(at: now) else { return }
        switch action {
        case .nowPlaying(let track):
            Task {
                // As soon as possible, but services can't take "now playing" back once it's set (it lingers
                // for about the track's length), so wait a moment: a track skipped straight past, or a play/pause
                // blip, never shows up.
                try? await Task.sleep(for: .seconds(5))
                guard let play = scrobbles.play, play.track.isSameSong(as: track),
                      activePlayer != nil || machine.state == .playing else { return }
                for service in routed(await activeScrobbleServices(), for: source) {
                    do {
                        try await service.updateNowPlaying(track)
                        logger.info("Now playing \(track.displayName) sent to \(await service.displayName)")
                    } catch {
                        note("\(await service.displayName) now playing failed: \(error.localizedDescription)")
                    }
                }
                await refreshLastFMStatus()
            }
        case .scrobble(let track, let startedAt):
            Task {
                let has = await scrobble(track, startedAt: startedAt, to: routed(await activeScrobbleServices(), for: source))
                announceScrobble(track, startedAt: startedAt, to: has)
            }
        }
    }

    /// Sends a play to these services, skipping any that already have it, and records what happened in the
    /// history. Returns the destinations that have it now (sent, queued or already there).
    @discardableResult
    private func scrobble(_ track: Track, startedAt: Date, to services: [any ScrobbleService],
                          for host: String? = nil) async -> [String] {
        let entryID = history.entry(for: track, startedAt: startedAt)?.id
        var sentTo: [String] = []
        var has: [String] = []
        for service in services {
            let name = await service.displayName
            if let destination = await service.destination { has.append(destination) }
            if history.alreadyScrobbled(track, startedAt: startedAt, service: service.id) {
                note("Not scrobbling \(track.displayName) to \(name): already sent this play")
                continue
            }
            if skipDuplicateScrobbles,
               let recent = try? await service.recentScrobbles(from: startedAt.addingTimeInterval(-1800), to: Date().addingTimeInterval(60)),
               let duplicate = RemoteScrobble.duplicate(of: track, startedAt: startedAt, in: recent) {
                let time = duplicate.date.formatted(date: .omitted, time: .shortened)
                note("Not scrobbling \(track.displayName) to \(name): already there at \(time)")
                setScrobble(.skippedDuplicate("Already on \(name) at \(time)"), service: service.id, entryID)
                continue
            }
            do {
                try await service.scrobble(track, startedAt: startedAt)
                setScrobble(.scrobbled, service: service.id, entryID)
                sentTo.append(name)
            } catch {
                setScrobble(.queued, service: service.id, entryID)
                note("\(name): scrobble queued for later (\(error.localizedDescription))")
            }
        }
        if !sentTo.isEmpty {
            note("Scrobbled \(track.displayName) to \(sentTo.joined(separator: ", "))\(host.map { " for \(Self.shown($0))" } ?? "")")
        }
        await refreshLastFMStatus()
        return has
    }

    /// Where the play behind a scrobble action came from: its history entry's name, else what's playing now.
    private func scrobbleSource(of action: ScrobbleTracker.Action) -> String? {
        let (track, startedAt): (Track, Date?) = switch action {
        case .nowPlaying(let t): (t, scrobbles.play?.startedAt)
        case .scrobble(let t, let at): (t, at)
        }
        let entry = history.entries.last { e in
            e.source != .anotherMac && e.track.isSameSong(as: track)
                && (startedAt.map { abs(e.startedAt.timeIntervalSince($0)) < 120 } ?? true)
        }
        return entry?.sourceName ?? currentScrobbleSource
    }

    /// Every ThUNER tells the others where each play went, so a Mac deferring to it can send the play to services
    /// it doesn't have.
    private func announceScrobble(_ track: Track, startedAt: Date, to destinations: [String], paused: Bool = false) {
        peers.sendScrobbled(track, startedAt: startedAt, to: destinations, paused: paused, defersTo: deferTo)
    }

    /// The Mac this one defers to scrobbled a play: send it to this Mac's services it didn't, so a service set up on only
    /// one Mac still gets the records. Nothing while scrobbling is paused on either Mac.
    private func relayScrobble(_ track: Track, startedAt: Date, from host: String, skipping destinations: [String],
                               paused: Bool) {
        let before = history
        let id = history.record(track, startedAt: startedAt, source: .anotherMac, host: host)
        if !paused { history.setScrobbledElsewhere(destinations, for: id) }
        if history != before { saveHistory() }
        guard !paused, !radioMode, scrobblingEnabled, hasScrobbleService else { return }
        guard scrobbleSources.allows(host) else {
            note("Not scrobbling \(track.displayName) for \(Self.shown(host)): \(Self.shown(host)) is switched off here")
            return
        }
        Task {
            var missing: [any ScrobbleService] = []
            for service in routed(await activeScrobbleServices(), for: host) {
                if let destination = await service.destination, destinations.contains(destination) { continue }
                missing.append(service)
            }
            guard !missing.isEmpty else { return }
            await scrobble(track, startedAt: startedAt, to: missing, for: host)
        }
    }

    private func setScrobble(_ status: PlayHistory.ScrobbleStatus, service: String, _ id: UUID?) {
        guard let id else { return }
        history.setScrobble(status, service: service, for: id)
        saveHistory()
    }

    // MARK: ListenBrainz-style services

    /// Detects the server type (if not given), checks the token, and saves the service.
    func addListenBrainzService(name: String, kind: ListenBrainzService.Config.Kind?, serverURL: String, token: String) async throws {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        var detected = kind
        if detected == nil { detected = await ListenBrainzService.detectKind(serverURL: serverURL) }
        var config = ListenBrainzService.Config(
            name: name.isEmpty ? (detected ?? .other).rawValue : name,
            kind: detected ?? .other,
            serverURL: serverURL)
        config.username = try await ListenBrainzService.validate(config, token: token)
        Keychain.write(token, account: ListenBrainzService.tokenAccount(config.id))
        listenBrainzConfigs.append(config)
        listenBrainzServices[config.id] = ListenBrainzService(config: config)
        saveListenBrainzConfigs()
        note("Connected to \(config.name)\(config.username.map { " as \($0)" } ?? "")")
        await refreshScrobbleStatus()
        catchUpScrobbling()
    }

    func removeListenBrainzService(_ id: UUID) {
        listenBrainzConfigs.removeAll { $0.id == id }
        listenBrainzServices[id] = nil
        Keychain.delete(account: ListenBrainzService.tokenAccount(id))
        saveListenBrainzConfigs()
        Task { await refreshScrobbleStatus() }
    }

    func setListenBrainzService(_ id: UUID, enabled: Bool) {
        guard let i = listenBrainzConfigs.firstIndex(where: { $0.id == id }) else { return }
        listenBrainzConfigs[i].enabled = enabled
        let config = listenBrainzConfigs[i]
        saveListenBrainzConfigs()
        Task {
            await listenBrainzServices[id]?.update(config)
            await refreshScrobbleStatus()
            if enabled { catchUpScrobbling() }
        }
    }

    /// "Last.fm", or a ListenBrainz-style service's name, for a history entry's service id.
    func scrobbleServiceName(_ id: String) -> String {
        if id == lastFM.id { return "Last.fm" }
        return listenBrainzConfigs.first { $0.id.uuidString == id }?.name ?? "Removed service"
    }

    private func saveListenBrainzConfigs() {
        if let data = try? JSONEncoder().encode(listenBrainzConfigs) { defaults.set(data, forKey: "listenBrainzServices") }
    }

    // MARK: History

    nonisolated private static var historyURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("\(Demo.folderName)/history.json")
    }

    /// Serial, so saves land in the order they were made and an older snapshot never overwrites a newer one.
    nonisolated private static let historyQueue = DispatchQueue(label: "com.idallas.thuner.history", qos: .utility)

    /// Deletes plays from the history (the History window). Doesn't touch what was already scrobbled.
    func deleteHistory(_ ids: Set<UUID>) {
        let before = history.entries.count
        history.remove(ids)
        let removed = before - history.entries.count
        guard removed > 0 else { return }
        saveHistory()
        note("Deleted \(removed) \(removed == 1 ? "play" : "plays") from the history")
    }

    private func saveHistory() {
        let snapshot = history
        Self.historyQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: Self.historyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.historyURL, options: .atomic)
        }
    }

    private func flushScrobbles() async {
        for service in await activeScrobbleServices() where await service.pendingCount > 0 {
            do {
                try await service.flush()
            } catch {
                let name = await service.displayName
                logger.notice("\(name) flush failed: \(error.localizedDescription)")
            }
        }
        await refreshLastFMStatus()
    }

    private func perform(_ actions: [NowPlayingMachine.Action]) {
        for action in actions {
            switch action {
            case .query:
                runQuery()
            case .push(let track):
                if activePlayer != nil { break }
                if canPush(at: Date()) {
                    push(track)
                } else {
                    deferredPush = track
                    note("Confirmed \(track.displayName), but \(lastDeferral.target.map(Self.shown) ?? "the other Mac") has the display")
                }
            case .showIdleImage:
                guard activePlayer == nil, canPush(at: Date()) else { break }
                note("Long silence; clearing the Tuneshine")
                clearDisplay()
            }
        }
    }

    /// For working out why Shazam misses (`defaults write com.idallas.thuner saveMissedClips -bool YES`): the
    /// audio of the last miss, exactly as Shazam got it, in ~/Library/Caches/Thuner/missed-clip.wav.
    private static func saveClip(_ samples: [Float], sampleRate: Double) {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        let folder = caches.appendingPathComponent("Thuner")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let url = folder.appendingPathComponent("missed-clip.wav")
        try? FileManager.default.removeItem(at: url)
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        } catch {
            ThunerLogger("app").error("Couldn't save the missed clip: \(error.localizedDescription)")
        }
    }

    private func runQuery() {
        guard let samples = capture.ring.latest(seconds: machine.timing.sampleDuration) else {
            // Not enough audio buffered yet (capture just restarted); treat as a miss and try again shortly.
            perform(machine.handle(.noMatch, at: Date()))
            return
        }
        Task {
            let outcome = await matcher.match(samples: samples, sampleRate: capture.ring.sampleRate)
            switch outcome {
            case .match(let m):
                shazamStatus = .ok
                let length = m.track.duration.map { " of \(Self.format($0))" } ?? ""
                note("Match: \(m.track.displayName) at \(Self.format(m.offset))\(length)")
            case .noMatch:
                shazamStatus = .ok
                note("No match")
                if UserDefaults.standard.bool(forKey: "saveMissedClips") {
                    Self.saveClip(samples, sampleRate: capture.ring.sampleRate)
                }
            case .error(let message):
                // ShazamCore error 102: the ShazamKit App Service isn't enabled for this bundle ID.
                if message.contains("error 102") { shazamStatus = .serviceNotEnabled }
                note("Match error: \(message)")
            }
            perform(machine.handle(outcome, at: Date()))
        }
    }

    /// Remembers what the Tuneshine has confirmed it's showing, so it can be shown again after a relaunch.
    private func saveConfirmedDisplay(_ track: Track?) {
        if let track, let data = try? JSONEncoder().encode(track) {
            defaults.set(data, forKey: "lastDisplayed")
        } else {
            defaults.removeObject(forKey: "lastDisplayed")
        }
    }

    private func push(_ track: Track, attempt: Int = 1) {
        pushRetry = nil
        clearRetry = nil
        note("Showing \(track.displayName)")
        if Demo.isOn { return }
        lastHeartbeat = Date()
        peers.send(.push, defersTo: deferTo,
                   nowPlaying: activePlayer.map { $0.notMusic && $0.track.isSameSong(as: track) } == true ? nil : track)
        let display = display
        enqueueDisplay { [self] in
            do {
                try await display.show(track)
                saveConfirmedDisplay(track)
            } catch {
                // Only retry if this is still what should be showing (a newer push supersedes it).
                if attempt < 3, let shown = machine.displayed, shown.isSameSong(as: track) {
                    note("Tuneshine push failed (\(error.localizedDescription)); retrying in 20s")
                    pushRetry = (track, attempt + 1, Date().addingTimeInterval(20))
                } else {
                    note("Tuneshine push failed: \(error.localizedDescription)")
                }
                await checkTuneshine()
            }
        }
    }

    private func received(_ message: PeerLink.Message) {
        // Who it defers to (ThUNERs from before "Defer to" don't say; take a turntable Mac as no one).
        if let theirs = message.defersTo { peersDeferTo[message.host] = theirs } else { peersDeferTo[message.host] = nil }
        if migratingSecondary, message.role == PushArbiter.Role.primary.rawValue {
            deferTo = message.host
            note("Deferring to \(Self.shown(message.host)), the turntable Mac (Settings → General → Defer to)")
        }
        deferralChanged()
        // Only the Mac this one defers to matters from here on.
        guard let target = lastDeferral.target, Deferral.sameMac(message.host, target) else { return }
        let hadControl = peerHasControl
        switch message.event {
        case .idle:
            arbiter.primaryWentIdle()
            remote = nil
            remotePlay = nil
            overridingPeer = false
            if hadControl { note("\(Self.shown(message.host)) went quiet; listening here again") }
        case .active, .push:
            arbiter.primaryWasActive(at: Date())
            remote = RemoteNowPlaying(host: message.host, track: message.nowPlaying, updatedAt: Date())
            if let track = message.nowPlaying { remoteLastTrack = (track, Date()) }
            // The other Mac's plays go in this Mac's history too (it scrobbles them itself, if it does).
            // Repeats of the same play (every heartbeat carries it) just update its row.
            if let track = message.nowPlaying {
                // Each message dates the play from when this Mac first heard of it, not from the message: dated
                // "now", a song longer than the same-play window got a second row partway through.
                let startedAt: Date
                if let play = remotePlay, play.host == message.host, play.track.isSameSong(as: track) {
                    startedAt = play.startedAt
                } else {
                    startedAt = Date()
                    remotePlay = (message.host, track, startedAt)
                }
                let before = history
                history.record(track, startedAt: startedAt, source: .anotherMac, host: message.host)
                if history != before { saveHistory() }
            }
            if !hadControl, peerHasControl { note("\(Self.shown(message.host)) is playing; pausing here") }
            if message.event == .push { note("\(Self.shown(message.host)) is showing \(message.track ?? "a track")") }
        case .scrobbled:
            if let track = message.nowPlaying, let startedAt = message.startedAt {
                relayScrobble(track, startedAt: startedAt, from: message.host, skipping: message.scrobbledTo ?? [],
                              paused: message.scrobblingPaused == true)
            }
        }
        updateCapture()
    }

    // MARK: Helpers

    /// Whether music is playing right now, for the floating cover: a player is playing, or the mic hears
    /// audio and there's a cover up for it.
    private var musicIsPlaying: Bool {
        activePlayer != nil || (machine.state != .idle && machine.displayed != nil)
            || (peerHasControl && remote?.track != nil)
    }

    private func updateFloatingCoverDimming(at now: Date) {
        if machine.displayed != lastLocalDisplayed {
            lastLocalDisplayed = machine.displayed
            if machine.displayed != nil { localDisplayedAt = now }
            // For the next launch; empty data once cleared, so a cleared cover doesn't come back.
            defaults.set(machine.displayed.flatMap { try? JSONEncoder().encode($0) } ?? Data(), forKey: "localDisplayed")
        }
        if let track = shownTrack, track != lastShownTrack {
            notifyIfNewSong(track, after: lastShownTrack)
            lastShownTrack = track
        }
        // A paused player counts as something to come back to: its play button stays at full strength.
        let active = musicIsPlaying || controllablePlayer != nil
        if active { coverQuietSince = nil } else if coverQuietSince == nil { coverQuietSince = now }
        let dimmed = floatingCoverDims && coverQuietSince.map { now.timeIntervalSince($0) >= Self.coverDimAfter } == true
        if dimmed != floatingCoverDimmed { floatingCoverDimmed = dimmed }
    }

    private func applyFloatingCover() {
        if showFloatingCover {
            if floatingCover == nil { floatingCover = FloatingCoverController(model: self) }
            floatingCover?.show()
        } else {
            floatingCover?.hide()
        }
    }

    private func applyTiming() {
        machine.timing.idleImageDelay = idleImageMinutes > 0 ? idleImageMinutes * 60 : nil
    }

    private func note(_ text: String) {
        logger.activity(text)
        log.insert(LogEntry(date: Date(), text: text), at: 0)
        if log.count > 50 { log.removeLast(log.count - 50) }
    }

    private func save(_ value: Any?, _ key: String) {
        defaults.set(value, forKey: key)
    }

    static func format(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

extension UserDefaults {
    /// For watching the key: `defaults write` from another process shows up here too.
    @objc dynamic var streamPassword: String? { string(forKey: "streamPassword") }
}
