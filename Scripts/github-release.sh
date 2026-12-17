#!/bin/zsh
# Makes the GitHub Release for a stable version: tag v<version> on the commit that set it (its subject is the
# version, as after a release), the release notes from the website's updates folder, and the website's disk image
# attached, so people who look under Releases on GitHub find it. Run after release.sh and promote-release.sh have
# made the disk image and the version commit is pushed:
#
#   Scripts/github-release.sh 1.0
#
# Test builds don't get one. Needs the gh CLI, signed in with access to the repo.
set -euo pipefail
cd "${0:A:h}/.."
[[ -f Scripts/config.local.sh ]] && source Scripts/config.local.sh

VERSION=${1:?usage: Scripts/github-release.sh <version>}
[[ $VERSION == *-* ]] && { echo "error: $VERSION is a test build; only stable versions get a GitHub Release" >&2; exit 1; }
WEBSITE_DIR=${WEBSITE_DIR:?set WEBSITE_DIR in Scripts/config.local.sh}
DMG=$WEBSITE_DIR/thuner/disk-images/ThUNER-$VERSION.dmg
NOTES=$WEBSITE_DIR/thuner/updates/ThUNER-$VERSION.html
[[ -f $DMG ]] || { echo "error: no disk image at $DMG (release.sh or promote-release.sh makes it)" >&2; exit 1; }

COMMIT=$(git log --format=%H --grep "^$VERSION\$" -1 origin/main)
[[ -n $COMMIT ]] || { echo "error: no pushed commit named \"$VERSION\" on origin/main; commit and push the version first" >&2; exit 1; }

BODY=$(mktemp)
trap 'rm -f $BODY' EXIT
{
  print -r -- "**Download:** \`ThUNER-$VERSION.dmg\` below, or from [idallas.com/software/thuner](https://idallas.com/software/thuner/). Open it and drag ThUNER to Applications. It keeps itself up to date from there."
  print
  [[ -f $NOTES ]] && cat "$NOTES"
  print
  print -r -- "macOS 15 or later, Apple silicon and Intel."
} > $BODY

gh release create "v$VERSION" "$DMG" --target "$COMMIT" --title "ThUNER $VERSION" --notes-file $BODY --latest
