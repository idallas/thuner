#!/bin/zsh
# Makes the website's disk image from a notarized app: the app and an Applications link on the drag-to-install
# background, signed, notarized and stapled. release.sh runs it; it can also make one for a version already
# released, from that version's zip.
#
#   Scripts/make-dmg.sh build/Thuner.app ThUNER-0.15.1.dmg
#   Scripts/make-dmg.sh path/to/ThUNER-0.15.0.zip ThUNER-0.15.0.dmg
#
# Updates stay zips (Sparkle and its deltas use those); the disk image is only for the first download, so people
# drag ThUNER to Applications instead of running it from Downloads, where macOS runs it from a read-only copy
# (App Translocation) that Sparkle can't update.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
[[ -f Scripts/config.local.sh ]] && source Scripts/config.local.sh
SOURCE=${1:?usage: Scripts/make-dmg.sh <Thuner.app or release zip> <output.dmg>}
DMG=${2:?usage: Scripts/make-dmg.sh <Thuner.app or release zip> <output.dmg>}
NOTARY_PROFILE=${NOTARY_PROFILE:-thuner-notary}

STAGE=build/dmg-stage
rm -rf $STAGE && mkdir -p $STAGE
if [[ $SOURCE == *.zip ]]; then
  ditto -xk "$SOURCE" $STAGE
else
  ditto "$SOURCE" $STAGE/Thuner.app
fi
APP=$STAGE/Thuner.app
[[ -d $APP ]] || { echo "error: no Thuner.app in $SOURCE" >&2; exit 1; }
# The app must already be notarized and stapled, so it opens offline from the disk image too.
xcrun stapler validate -q $APP || { echo "error: $APP isn't notarized and stapled" >&2; exit 1; }
# Named as the app is spelled, so it's ThUNER in Applications. The signature covers the bundle's contents, not
# its folder's name; Sparkle's updates (zips of Thuner.app) install over whatever the app is called. Through a
# temporary name, since the disk is case-insensitive.
mv $APP $STAGE/ThUNER-renaming.app && mv $STAGE/ThUNER-renaming.app $STAGE/ThUNER.app
APP=$STAGE/ThUNER.app
codesign --verify --deep --strict $APP

DMGBUILD=build/dmg-venv/bin/dmgbuild
if [[ ! -x $DMGBUILD ]]; then
  python3 -m venv build/dmg-venv
  build/dmg-venv/bin/pip install -q dmgbuild
fi
rm -f "$DMG"
$DMGBUILD -s Scripts/dmg-settings.py -D "app=$APP" -D root=. "ThUNER" "$DMG" 2>&1 | grep -v deprecated || true
[[ -f $DMG ]] || { echo "error: dmgbuild made no disk image" >&2; exit 1; }

if [[ ${SIGN_IDENTITY:--} == - ]]; then
  echo "note: $DMG is unsigned and not notarized (no SIGN_IDENTITY in Scripts/config.local.sh)" >&2
else
  codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG"
  echo "Notarizing the disk image…"
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose "$DMG"
fi
rm -rf $STAGE
echo "Made $DMG"
