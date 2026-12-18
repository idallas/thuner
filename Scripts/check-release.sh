#!/bin/zsh
# Checks a release as people get it: downloads it from the live website and verifies it, so nothing is taken on
# trust from the local build.
#
#   Scripts/check-release.sh 1.0.2              # a stable release: the update zip, the disk image, the pages
#   Scripts/check-release.sh 1.0.2-beta.3       # a test build: the update zip only
#
# The update (appcast item → zip): the right channel, the length and EdDSA signature the appcast gives, the app
# inside signed by the team, notarized with its ticket stapled, and the version and build number the appcast says.
# A stable release also: the disk image (versioned and ThUNER-latest.dmg, the same file), signed, notarized and
# stapled, holding ThUNER.app (that version) and an Applications link; and every download link on the overview,
# guide and integrations pages pointing at it.
#
# Run after Scripts/deploy-website.sh (and after promote-release.sh + deploy for a promoted build). Exits non-zero
# on the first failure, saying what failed.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}

version=${1:?usage: Scripts/check-release.sh VERSION}
site=${CHECK_SITE:-https://idallas.com}
base=$site/software/thuner
work=$(mktemp -d -t thuner-check)
mounted=""
cleanup() {
  [[ -n $mounted ]] && hdiutil detach -quiet "$mounted" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

failures=0
pass() { print -- "  ✓ $*"; }
fail() { print -- "  ✗ $*"; failures=$((failures + 1)); }
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }

# A downloaded file: fetched with no cache, so a stale CDN copy shows up as a failure.
fetch() { curl -fsSL -H "Cache-Control: no-cache" -o "$2" "$1"; }

# The app's checks, shared by the zip and the disk image.
check_app() {
  local app=$1 want_version=$2 want_build=${3:-}
  local plist=$app/Contents/Info.plist
  local got_version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$plist" 2>/dev/null || true)
  [[ $got_version == $want_version ]] && pass "version $got_version" || fail "version is '$got_version', expected $want_version"
  if [[ -n $want_build ]]; then
    local got_build=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$plist" 2>/dev/null || true)
    [[ $got_build == $want_build ]] && pass "build $got_build" || fail "build is '$got_build', appcast says $want_build"
  fi
  check "signature valid (codesign --verify --deep --strict)" codesign --verify --deep --strict "$app"
  check "accepted by Gatekeeper (spctl, notarized Developer ID)" spctl --assess --type execute "$app"
  check "notarization ticket stapled" xcrun stapler validate "$app"
  local authority=$(codesign -dvv "$app" 2>&1 | grep -m1 '^Authority=' || true)
  [[ $authority == "Authority=Developer ID Application:"* ]] && pass "signed with a Developer ID" || fail "signed by '$authority'"
}

print "ThUNER $version from $base"

# --- The update ---------------------------------------------------------------------------------------------------
print "Appcast"
fetch "$base/appcast.xml" "$work/appcast.xml" || { print "  ✗ couldn't download the appcast"; exit 1; }
# The item for this version: its build, channel, enclosure URL, length and signature.
item=$(/usr/bin/python3 -I - "$work/appcast.xml" "$version" <<'PY'
import sys, xml.etree.ElementTree as ET
S = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
root = ET.parse(sys.argv[1]).getroot()
for item in root.iter("item"):
    if item.findtext(S + "shortVersionString") == sys.argv[2]:
        e = item.find("enclosure")
        print(item.findtext(S + "version"), item.findtext(S + "channel") or "stable",
              e.get("url"), e.get("length"), e.get(S + "edSignature"), sep="\t")
        break
PY
)
[[ -n $item ]] || { print "  ✗ $version isn't in the appcast"; exit 1; }
IFS=$'\t' read -r build channel zip_url zip_length zip_signature <<< "$item"
pass "$version is in the appcast (build $build, channel $channel)"
stable=true
[[ $version == *-* ]] && stable=false
if $stable; then
  [[ $channel == stable ]] && pass "offered to everyone" || fail "still in the $channel channel (promote it)"
else
  [[ $channel == testing ]] && pass "offered to test builds only" || fail "a test build in the $channel channel"
fi

print "Update zip"
fetch "$zip_url" "$work/update.zip" || { fail "couldn't download $zip_url"; exit 1; }
size=$(stat -f %z "$work/update.zip")
[[ $size == $zip_length ]] && pass "length $size matches the appcast" || fail "length $size, appcast says $zip_length"
public_key=$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" Resources/Info.plist)
check "EdDSA signature matches the appcast and ThUNER's public key" \
  swift Scripts/verify-ed-signature.swift "$work/update.zip" "$zip_signature" "$public_key"
mkdir "$work/zip"
ditto -x -k "$work/update.zip" "$work/zip"
zip_app=("$work"/zip/*.app(N))
(( ${#zip_app} == 1 )) && pass "holds ${zip_app[1]:t}" || { fail "expected one app in the zip"; exit 1; }
check_app "${zip_app[1]}" "$version" "$build"

# --- The disk image and the pages (stable releases) ----------------------------------------------------------------
if $stable; then
  print "Disk image"
  fetch "$base/updates/ThUNER-$version.dmg" "$work/ThUNER.dmg" || { fail "couldn't download ThUNER-$version.dmg"; exit 1; }
  pass "downloaded ThUNER-$version.dmg"
  if fetch "$base/updates/ThUNER-latest.dmg" "$work/latest.dmg" && cmp -s "$work/ThUNER.dmg" "$work/latest.dmg"; then
    pass "ThUNER-latest.dmg is the same file"
  else
    fail "ThUNER-latest.dmg isn't this release's disk image"
  fi
  check "disk image accepted by Gatekeeper" spctl --assess --type open --context context:primary-signature "$work/ThUNER.dmg"
  check "disk image's ticket stapled" xcrun stapler validate "$work/ThUNER.dmg"
  mounted=$(hdiutil attach -nobrowse -readonly -noautoopen -mountrandom "$work" "$work/ThUNER.dmg" 2>/dev/null | awk -F'\t' '/\/Volumes\/|thuner-check/ {print $NF}' | tail -1)
  [[ -d $mounted ]] && pass "opens" || { fail "won't open"; exit 1; }
  # By its real name: the disk image's filesystem ignores case, so -d would accept Thuner.app (1.0's).
  dmg_app=$(ls "$mounted" | grep -i '^thuner\.app$' || true)
  [[ $dmg_app == ThUNER.app ]] && pass "holds ThUNER.app" || fail "holds '${dmg_app:-no app}', expected ThUNER.app"
  [[ -L $mounted/Applications && $(readlink "$mounted/Applications") == /Applications ]] \
    && pass "has the Applications link" || fail "no Applications link"
  [[ -n $dmg_app ]] && check_app "$mounted/$dmg_app" "$version" "$build"
  hdiutil detach -quiet "$mounted" && mounted=""

  print "Website download links"
  for page in "" /guide /integrations; do
    links=$(curl -fsSL -H "Cache-Control: no-cache" "$base$page" | grep -oE 'href="[^"]*\.dmg[^"]*"' | sort -u || true)
    if [[ -z $links ]]; then
      fail "${page:-/ (overview)}: no download link"
    elif [[ $links == "href=\"/software/thuner/updates/ThUNER-$version.dmg\"" ]]; then
      pass "${page:-/ (overview)}: every link is ThUNER-$version.dmg"
    else
      fail "${page:-/ (overview)}: links to ${${links//href=/}//$'\n'/, }"
    fi
  done
fi

print
if (( failures )); then
  print "$failures check(s) failed."
  exit 1
fi
print "All checks passed."
