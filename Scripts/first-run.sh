#!/bin/zsh
# Puts ThUNER back to how a new user meets it, for testing the first run, and back again afterwards.
#
#   Scripts/first-run.sh save      quit ThUNER, set its settings and data aside, reset its permissions
#   Scripts/first-run.sh restore   quit ThUNER, throw away what the test made, put the saved ones back
#   Scripts/first-run.sh status    whether something is set aside, and since when
#
# Set aside (moved, never deleted) into ~/Library/Application Support/Thuner-first-run/: the settings
# (com.idallas.thuner, exported), the data folder (history, scrobble queue, stream log, activity) and the caches.
# Not touched: the Keychain (Last.fm, ListenBrainz-style services, the stream password, other Macs' activity
# tokens), so a scrobbling service still shows as connected; Local Network and notification permissions, which
# macOS doesn't let a script reset (a fresh user account is the truest first run). Permissions that are reset
# (microphone, Automation, Accessibility and the rest tccutil knows) aren't restored: macOS asks again.
# The development build shares the bundle ID, so this applies to it too.
set -euo pipefail
DOMAIN=com.idallas.thuner
# For testing this script: FIRST_RUN_TEST=1 with HOME pointing elsewhere uses a throwaway settings domain and
# leaves ThUNER and its permissions alone.
TESTING=${FIRST_RUN_TEST:-}
[[ -n $TESTING ]] && DOMAIN=com.idallas.thuner.first-run-test
SUPPORT=$HOME/Library/Application\ Support
SAVED=$SUPPORT/Thuner-first-run
# What's set aside, and the name it has in $SAVED.
typeset -A PLACES
PLACES=(
  "$SUPPORT/Thuner" data
  "$HOME/Library/Caches/Thuner" caches
  "$HOME/Library/Caches/$DOMAIN" caches-$DOMAIN
)

quit_thuner() {
  [[ -z $TESTING ]] || return 0
  pgrep -xq Thuner || return 0
  echo "Quitting ThUNER…"
  pkill -x Thuner || true
  for _ in {1..20}; do pgrep -xq Thuner || return 0; sleep 0.5; done
  pkill -x Thuner || true; sleep 1
}

case ${1:-} in
save)
  [[ -e $SAVED ]] && { echo "error: something is already set aside (since $(<"$SAVED/saved-at")); run restore first" >&2; exit 1; }
  quit_thuner
  mkdir -p "$SAVED"
  date "+%Y-%m-%d %H:%M" > "$SAVED/saved-at"
  if defaults export $DOMAIN "$SAVED/settings.plist" 2>/dev/null; then
    defaults delete $DOMAIN >/dev/null 2>&1 || true
  fi
  for place name in ${(kv)PLACES}; do
    if [[ -e $place ]]; then mv "$place" "$SAVED/$name"; fi
  done
  if [[ -z $TESTING ]]; then
    tccutil reset All $DOMAIN >/dev/null
    echo "Reset ThUNER's permissions (macOS will ask again)"
  fi
  echo "Set aside in $SAVED. Open ThUNER for its first run; Scripts/first-run.sh restore puts it all back."
  ;;
restore)
  [[ -d $SAVED ]] || { echo "error: nothing set aside (no $SAVED)" >&2; exit 1; }
  quit_thuner
  # What the test run made goes; what was set aside comes back.
  defaults delete $DOMAIN >/dev/null 2>&1 || true
  if [[ -f $SAVED/settings.plist ]]; then defaults import $DOMAIN "$SAVED/settings.plist"; fi
  for place name in ${(kv)PLACES}; do
    rm -rf "$place"
    if [[ -e $SAVED/$name ]]; then mv "$SAVED/$name" "$place"; fi
  done
  echo "Restored what was set aside $(<"$SAVED/saved-at")."
  rm -rf "$SAVED"
  echo "Permissions reset by save stay reset: macOS asks again the first time each is needed."
  ;;
status)
  if [[ -d $SAVED ]]; then echo "Set aside since $(<"$SAVED/saved-at"): $SAVED"; else echo "Nothing set aside"; fi
  ;;
*)
  echo "usage: Scripts/first-run.sh save|restore|status" >&2; exit 1 ;;
esac
