# ThUNER

_The h is silent._ A free and open source listening toolkit for your Mac, to connect more with your music. Your record's cover on a screen, every play counted, the turntable in the kitchen, your own scripts. It started as a fix for one turntable and kept growing.

Wherever you listen:

<table>
<tr>
<td width="50%"><img src="docs/card-record.png" alt="A record on the turntable, its cover in the menu bar and on a Tuneshine"><br>Put on a record and its cover shows in your menu bar, and on a <a href="https://tuneshine.rocks">Tuneshine</a> or in Last.fm if you have them.</td>
<td width="50%"><img src="docs/card-player.png" alt="Apple Music playing, read straight from the app"><br>Play Spotify, Apple Music or a website and ThUNER gets the exact track from the player, no mic needed.</td>
</tr>
<tr>
<td width="50%"><img src="docs/card-room.png" alt="A song heard through the Mac's microphone"><br>Music playing in the room? Your Mac's microphone hears it, whether it's the radio, a speaker or the TV.</td>
<td width="50%"><img src="docs/card-stream.png" alt="The turntable's sound played by a Mac in another room"><br>Hear your turntable in another room, played by a Mac in the kitchen or office.</td>
</tr>
</table>

_Free and open source (MIT) · macOS 15 or later · Apple silicon and Intel · No Tuneshine required_

**[Download ThUNER](https://idallas.com/software/thuner/)** · [Setup guide](https://idallas.com/software/thuner/guide) · [Integrations](https://idallas.com/software/thuner/integrations) · [Feedback](https://github.com/idallas/thuner/issues)

## The tools

![Where the music comes from (a turntable, the room, Apple Music, Spotify, websites, other apps and AirPlay) and where ThUNER sends it (the menu bar, a Tuneshine, any screen, Last.fm and ListenBrainz, another Mac's speakers, your automations)](docs/diagram.png)

- **Digital cover art.** The cover of whatever's playing on a [Tuneshine](https://tuneshine.rocks), in any browser on your network, in the menu bar, a floating window, a widget and banners.
- **Multi-scrobbler.** Last.fm, ListenBrainz, Koito, Maloja and multi-scrobbler, together or source by source, and records count too.
- **Listening history.** Every play from every source in one list, scrobbled or not, exported as text or a spreadsheet with Apple Music and Spotify links.
- **Low-latency streaming.** Your turntable played by a Mac in another room, uncompressed, a few milliseconds behind on Ethernet, with an optional password.
- **Built-in Shazam.** A record, the radio or a speaker in the room, identified from the Mac's input or microphone. Apple Music, Spotify, websites (through [Web Scrobbler](https://web-scrobbler.com)), other apps and AirPlay are read directly.
- **Automatable.** Shortcuts actions, a local HTTP API with live events, knobs on [Twist Commando](https://twistcommando.com) and Action Hero, and every setting over SSH.

<img src="docs/panel.png" width="330" align="right" alt="ThUNER's menu bar panel: a Mike D record playing on the Mac mini">

### In the menu bar

One click shows what's playing, where it's playing, and what ThUNER is doing about it:

- the record and its cover, and which Mac or app it's coming from
- what it's listening to, with a level meter and a pause button
- another Mac's stream, with its delay and both Macs' levels
- Activity: what it's waiting for, and why
- History and Settings, a click away

It keeps itself up to date.

<br clear="right">

### And there's even more…

- **Scrobbling, source by source.** Switch each source on or off: Apple Music, Spotify, a website, the turntable, each AirPlay sender on its own. Send each to its own mix of Last.fm and ListenBrainz servers. A play Last.fm already has, from another app or Mac, isn't sent twice.
- **Two Macs, one record.** The desk Mac can defer to the stereo Mac: it keeps its mic off and shows what's playing there. Each play goes to every service set up on either Mac, once.
- **Streaming to another room.** One ThUNER shares its input and another plays it: uncompressed, a few milliseconds of delay on Ethernet, resilient on Wi-Fi, optionally encrypted.
- **Any automation.** What's playing as JSON and as live events, and every control over your network, with a token. Scripts on the Mac itself need none. See [the control API](#the-control-api).
- **When it gets it wrong.** The Activity window says what ThUNER heard, what it matched, what it sent where, and what it's waiting for. Another Mac's log can be read from this one.

### How it listens

It identifies a line-in, a microphone or the Mac's own audio with ShazamKit, and waits for two results that agree before changing anything. It stays quiet below an adjustable silence threshold, and checks each confirmed track again near its predicted end. While Apple Music, Spotify or another app says what's playing, the mic stays off.

## Requirements

- macOS 15 or later, Apple silicon or Intel.
- Xcode 16 or later to build.

## Building

```bash
swift test
```

```bash
Scripts/build-app.sh
```

This builds `build/Thuner.app`, signed ad-hoc unless you configure a signing identity.

**ShazamKit needs a signed app.** Apple only answers ShazamKit queries from an app that meets both of these conditions:

- It's signed by a **paid** Apple Developer team.
- Its App ID has the **ShazamKit** App Service turned on (Certificates, Identifiers & Profiles → Identifiers → your App ID → App Services).

An ad-hoc build runs fine, and Apple Music and Spotify, the Tuneshine, scrobbling, the web display and the API all work. But identifying audio fails with ShazamKit error 102. To build with your own team:

1. Copy `Scripts/config.example.sh` to `Scripts/config.local.sh`. Git ignores the copy.
2. Set `SIGN_IDENTITY` to your Developer ID Application certificate.
3. Set `BUNDLE_ID` to an App ID in your team that has ShazamKit turned on.

**Last.fm needs an API key.** No key is included in the source. Create one at [last.fm/api/account/create](https://www.last.fm/api/account/create) and enter it in Settings → Scrobbling. Once it's saved, `build-app.sh` builds it into your builds, so other Macs only need to approve the app on last.fm.

**Updates and stats.** Builds made from source never update themselves to official releases: development builds carry a version Sparkle won't replace. They also send no usage stats. If you publish your own builds, change `SUFeedURL` and `SUPublicEDKey` in `Resources/Info.plist` to point at your own appcast and key.

## Layout

- `Sources/ThunerCore`: pure logic, unit tested. Contains:
  - the Idle / Identifying / Playing state machine
  - the level gate
  - the two-Mac push arbiter
  - track identity
  - scrobble timing
  - play history
- `Sources/Thuner`: the app. Contains:
  - Core Audio capture (an IOProc on the input) and the System Audio process tap
  - ShazamKit matching and the player monitor
  - the Tuneshine client, the peer link and audio streaming
  - scrobbling services
  - the HTTP server and web display
  - the SwiftUI and AppKit interface
- `Scripts`: build, release (notarize, Sparkle appcast) and website deploy. The website itself lives in a separate repo.
- `docs`: images for this README (the same as the website's).

[`CLAUDE.md`](CLAUDE.md) has the detailed design notes: the Tuneshine API quirks, scrobbling rules and the control API.

## The control API

When the web display is on, ThUNER serves the following on port 47480:

- `GET /`: the web display.
- `GET /now.json`: what's playing.
- `GET /api/controls`: every control and its state.
- `GET /api/events`: Server-Sent Events.
- `POST /api/controls/<id>`: changes a control. The body is `{"value": 0-1}`, `{"press": true}` or `{"on": bool}`.

Changing anything needs the token from Settings → Controls, except from scripts on the same Mac. Settings → Display can also limit the server to this Mac only.

## Feedback

Problems, questions and ideas go in [GitHub Issues](https://github.com/idallas/thuner/issues). Say which ThUNER and macOS versions you have; ⋯ → About ThUNER shows ThUNER's.

## Built in the open

ThUNER began as a Shortcut that ran Shazam every 30 seconds and pushed the cover to a Tuneshine. It grew one itch at a time: scrobbling, a second Mac, streaming the turntable to the kitchen.

- **Runs headless.** Every setting works over SSH with `defaults write`, so a Mac mini with no screen can sit by the turntable.
- **Scriptable all the way down.** Every control is on the local HTTP API above, with live events.
- **Your scrobbles, your server.** Any ListenBrainz-compatible service works: ListenBrainz, Maloja, Koito, multi-scrobbler.

Found a bug, or want it to do something new? Open an issue, or better, a pull request.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). To report a security problem, see [SECURITY.md](SECURITY.md).

## License

MIT; see [LICENSE](LICENSE). Third-party licenses are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

### Name and icon

The MIT license covers the code, not the name or the icon. "ThUNER" and the ThUNER icon identify this project and the builds published at [idallas.com/software/thuner](https://idallas.com/software/thuner/). If you distribute a fork or a modified build, give it its own name and icon. Saying it's based on ThUNER is fine, and appreciated.

ThUNER isn't affiliated with or endorsed by Apple, Shazam, Spotify, Last.fm, ListenBrainz, Web Scrobbler or Tuneshine. Their names are used only to describe what ThUNER works with.

The name comes from an old nickname, after the surname Bethune, and it's a tuner: the bold letters spell TUNER. The h is silent.
