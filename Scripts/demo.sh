#!/bin/zsh
# Opens a demo copy of ThUNER for screenshots: a made-up record playing, a made-up history, nothing listened to or
# sent anywhere (see Sources/Thuner/Demo.swift).
#   Scripts/demo.sh            build "build/ThUNER Demo.app" and open it with fresh demo data
#   Scripts/demo.sh open       open the copy already built, with fresh demo data
#   Scripts/demo.sh quit       quit it
# The copy has its own bundle ID (com.idallas.thuner.demo), so its settings, data folder ("Thuner Demo" in
# Application Support and Caches) and Keychain items are its own; the real ThUNER keeps running beside it.
# Other Macs are shown as "Mac mini" (-peerDisplayName). Extra arguments go to the app, e.g.
#   Scripts/demo.sh open -openSettingsPane display
set -euo pipefail
cd "$(dirname "$0")/.."
DEMO_ID=com.idallas.thuner.demo
DEMO_APP="build/ThUNER Demo.app"
action=${1:-build}
[[ $action == build || $action == open || $action == quit ]] && shift || action=build

# Only if it's running: telling an app that isn't to quit opens it first.
quit_demo() {
  pgrep -f "ThUNER Demo.app/Contents/MacOS/Thuner" >/dev/null || return 0
  osascript -e "tell application id \"$DEMO_ID\" to quit" 2>/dev/null || true
  sleep 1
}

if [[ $action == quit ]]; then quit_demo; exit 0; fi

if [[ $action == build ]]; then
  # build-app.sh builds into build/Thuner.app; keep a dev build that's there.
  [[ -d build/Thuner.app ]] && mv build/Thuner.app build/Thuner-dev-aside.app
  trap '[[ -d build/Thuner-dev-aside.app ]] && { rm -rf build/Thuner.app; mv build/Thuner-dev-aside.app build/Thuner.app; }' EXIT
  BUNDLE_ID=$DEMO_ID Scripts/build-app.sh
  quit_demo
  rm -rf "$DEMO_APP"
  mv build/Thuner.app "$DEMO_APP"
fi

quit_demo
# Fresh demo data each time.
defaults delete $DEMO_ID 2>/dev/null || true
rm -rf "$HOME/Library/Application Support/Thuner Demo" "$HOME/Library/Caches/Thuner Demo"
defaults write $DEMO_ID onboardingComplete -bool YES
defaults write $DEMO_ID webDisplayEnabled -bool NO
defaults write $DEMO_ID twistCommandoEnabled -bool NO
defaults write $DEMO_ID SUEnableAutomaticChecks -bool NO
defaults write $DEMO_ID scrobblingEnabled -bool YES
defaults write $DEMO_ID showFloatingCover -bool YES
# The input shown in the panel: this Mac's built-in mic (never opened in demo mode), named "Living room".
mic=BuiltInMicrophoneDevice
defaults write $DEMO_ID inputDeviceUID "$mic"
defaults write $DEMO_ID inputNames -dict "$mic#0" "Living room"
open -n "$DEMO_APP" --args -demo YES -peerDisplayName "Mac mini" "$@"
echo "Opened $DEMO_APP"
