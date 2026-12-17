import AppKit
import SwiftUI

struct AboutView: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 112, height: 112)

            VStack(spacing: 4) {
                Wordmark().font(.system(size: 26))
                Text("Version \(model.updater.currentVersion)")
                    .font(.callout).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Text("A Swiss army knife for what's playing: takes the track from a turntable, the room, Apple Music, Spotify, a browser or any app, and sends it to a Tuneshine, any screen, Last.fm or the speakers in the next room.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button("Check for Updates…") { model.updater.checkForUpdates() }
                Link("Website", destination: URL(string: "https://idallas.com/software/thuner/")!)
                    .buttonStyle(.bordered)
                Link("Feedback", destination: URL(string: "https://github.com/idallas/thuner/issues")!)
                    .buttonStyle(.bordered)
                    .help("Problems, questions and ideas: ThUNER's GitHub Issues")
            }
            .fixedSize()  // the buttons at their full width (the window is sized to fit them)

            Divider()

            VStack(spacing: 3) {
                Text("Made by Dallas · Open source under the MIT License").font(.footnote.weight(.medium))
                Text("Song recognition by ShazamKit · Updates by Sparkle · Artwork from Apple Music and Spotify")
                    .font(.caption2).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(24)
        .frame(width: 400)
    }
}
