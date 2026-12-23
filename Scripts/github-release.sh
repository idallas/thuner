#!/bin/zsh
# Makes the GitHub Release for a version: tag v<version> on the commit that set it (its subject is the version, as
# after a release), the release notes from the website's updates folder, and the download attached, so people who
# look under Releases on GitHub find it. Run once the version commit is pushed:
#
#   Scripts/github-release.sh 1.0              a stable version, after promote-release.sh: the disk image, marked Latest
#   Scripts/github-release.sh 1.0.2-beta.5     a test build, after release.sh: its zip, marked as a pre-release
#
# Needs the gh CLI, signed in with access to the repo.
set -euo pipefail
cd "${0:A:h}/.."
[[ -f Scripts/config.local.sh ]] && source Scripts/config.local.sh

VERSION=${1:?usage: Scripts/github-release.sh <version>}
WEBSITE_DIR=${WEBSITE_DIR:?set WEBSITE_DIR in Scripts/config.local.sh}
NOTES=$WEBSITE_DIR/thuner/updates/ThUNER-$VERSION.html
if [[ $VERSION == *-* ]]; then
  PRERELEASE=1
  ASSET=$WEBSITE_DIR/thuner/updates/ThUNER-$VERSION.zip
  [[ -f $ASSET ]] || { echo "error: no zip at $ASSET (CHANNEL=testing Scripts/release.sh makes it)" >&2; exit 1; }
else
  PRERELEASE=0
  ASSET=$WEBSITE_DIR/thuner/disk-images/ThUNER-$VERSION.dmg
  [[ -f $ASSET ]] || { echo "error: no disk image at $ASSET (release.sh or promote-release.sh makes it)" >&2; exit 1; }
fi

COMMIT=$(git log --format=%H --grep "^$VERSION\$" -1 origin/main)
[[ -n $COMMIT ]] || { echo "error: no pushed commit named \"$VERSION\" on origin/main; commit and push the version first" >&2; exit 1; }

BODY=$(mktemp)
trap 'rm -f $BODY' EXIT
{
  if (( PRERELEASE )); then
    print -r -- "**A test build.** For the current release, see [idallas.com/software/thuner](https://idallas.com/software/thuner/)."
    print
    print -r -- "**Download:** \`ThUNER-$VERSION.zip\` below. Open it and ThUNER offers to move itself to Applications. To keep getting test builds, turn on Settings → Updates → Get test builds; otherwise it updates to the next stable release."
  else
  print -r -- "**Download:** \`ThUNER-$VERSION.dmg\` below, or from [idallas.com/software/thuner](https://idallas.com/software/thuner/). Open it and drag ThUNER to Applications. It keeps itself up to date from there."
  fi
  print
  [[ -f $NOTES ]] && cat "$NOTES"
  print
  print -r -- "macOS 15 or later, Apple silicon and Intel."
} > $BODY

if (( PRERELEASE )); then
  gh release create "v$VERSION" "$ASSET" --target "$COMMIT" --title "ThUNER $VERSION" --notes-file $BODY --prerelease --latest=false
else
  gh release create "v$VERSION" "$ASSET" --target "$COMMIT" --title "ThUNER $VERSION" --notes-file $BODY --latest
fi
