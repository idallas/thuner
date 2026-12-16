#!/bin/zsh
# Uploads the website folder (WEBSITE_DIR) to DEPLOY_TARGET, and the release files to DOWNLOADS_BUCKET, all set
# in Scripts/config.local.sh. Adds and updates files; never deletes anything remote.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -f Scripts/config.local.sh ]] && source Scripts/config.local.sh
: ${WEBSITE_DIR:?set WEBSITE_DIR in Scripts/config.local.sh (see Scripts/config.example.sh)}
[[ -n ${DEPLOY_TARGET:-} || -n ${DOWNLOADS_BUCKET:-} ]] ||
  { echo "error: set DEPLOY_TARGET and/or DOWNLOADS_BUCKET in Scripts/config.local.sh (see Scripts/config.example.sh)" >&2; exit 1; }
if [[ -n ${DEPLOY_TARGET:-} ]]; then
  rsync -avz --perms --exclude .DS_Store "$WEBSITE_DIR/" "$DEPLOY_TARGET"
  echo "Uploaded to $DEPLOY_TARGET"
fi

# Release files (appcast, release notes, zips and deltas) also go to object storage when DOWNLOADS_BUCKET is set:
# the site redirects /software/thuner/appcast.xml and /software/thuner/updates/… there and counts the downloads.
if [[ -n ${DOWNLOADS_BUCKET:-} ]]; then
  command -v rclone >/dev/null || { echo "error: install rclone (brew install rclone)" >&2; exit 1; }
  : ${DOWNLOADS_ENDPOINT:=https://s3.us-east-005.dream.io}
  # The bucket's keys come from 1Password (DOWNLOADS_OP_ITEM, fields access-key and secret-key), or from a
  # keys file (ACCESS_KEY=… and SECRET_KEY=…) if DOWNLOADS_KEYS names one. op uses a service account token
  # from the login keychain (item op-service-account) or ~/.config/op/token (for a headless Mac, whose
  # keychain is locked over SSH); otherwise the signed-in 1Password app.
  : ${DOWNLOADS_OP_ITEM:=op://agents/DreamObjects idallas-downloads}
  (
    if [[ -n ${DOWNLOADS_KEYS:-} ]]; then
      [[ -r $DOWNLOADS_KEYS ]] || { echo "error: no keys file at $DOWNLOADS_KEYS" >&2; exit 1; }
      source "$DOWNLOADS_KEYS"
    else
      command -v op >/dev/null || { echo "error: install the 1Password CLI (brew install 1password-cli), or set DOWNLOADS_KEYS" >&2; exit 1; }
      if [[ -z ${OP_SERVICE_ACCOUNT_TOKEN:-} ]]; then
        token=$(security find-generic-password -s op-service-account -w 2>/dev/null) ||
          { [[ -r $HOME/.config/op/token ]] && token=$(<$HOME/.config/op/token); } || token=
        [[ -n $token ]] && export OP_SERVICE_ACCOUNT_TOKEN=$token
      fi
      ACCESS_KEY=$(op read "$DOWNLOADS_OP_ITEM/access-key") && SECRET_KEY=$(op read "$DOWNLOADS_OP_ITEM/secret-key") ||
        { echo "error: couldn't read the keys from 1Password ($DOWNLOADS_OP_ITEM)" >&2; exit 1; }
    fi
    export RCLONE_CONFIG_DL_TYPE=s3 RCLONE_CONFIG_DL_PROVIDER=Ceph RCLONE_CONFIG_DL_ENDPOINT=$DOWNLOADS_ENDPOINT \
      RCLONE_CONFIG_DL_ACCESS_KEY_ID=$ACCESS_KEY RCLONE_CONFIG_DL_SECRET_ACCESS_KEY=$SECRET_KEY RCLONE_CONFIG_DL_ACL=public-read
    src=$WEBSITE_DIR/thuner dest=dl:$DOWNLOADS_BUCKET/thuner
    # Zips and deltas never change once made; the appcast and release notes can.
    rclone copy "$src" "$dest" --include "/updates/*.zip" --include "/updates/*.delta" \
      --header-upload "Cache-Control: public, max-age=31536000, immutable" --stats-one-line -q
    # The website's disk images live apart from updates/ here (generate_appcast would take them for archives),
    # but are served from updates/ like the zips: only that folder redirects to the bucket.
    if [[ -d $src/disk-images ]]; then
      rclone copy "$src/disk-images" "$dest/updates" --include "*.dmg" \
        --header-upload "Cache-Control: public, max-age=31536000, immutable" -q
    fi
    rclone copy "$src" "$dest" --include "/updates/*.html" --header-upload "Cache-Control: public, max-age=3600" -q
    rclone copy "$src" "$dest" --include "/appcast.xml" --header-upload "Cache-Control: no-cache" -q
    # A fixed address for the newest stable release (the first appcast item without a channel), for links
    # that shouldn't change: updates/ThUNER-latest.zip, and updates/ThUNER-latest.dmg once it has a disk image.
    latest=$(python3 - "$src/appcast.xml" <<'PY'
import re, sys, urllib.parse
xml = open(sys.argv[1]).read()
for item in re.findall(r"<item>.*?</item>", xml, flags=re.S):
    if "<sparkle:channel>" in item:
        continue
    url = re.search(r'<enclosure[^>]*\surl="([^"]+)"', item)
    if url:
        print(urllib.parse.unquote(url.group(1).rsplit("/", 1)[-1]))
        break
PY
)
    if [[ -n $latest && -f $src/updates/$latest ]]; then
      rclone copyto "$src/updates/$latest" "$dest/updates/ThUNER-latest.zip" \
        --header-upload "Cache-Control: public, max-age=300" -q
      echo "Latest stable: $latest (updates/ThUNER-latest.zip)"
      dmg=$src/disk-images/${latest%.zip}.dmg
      if [[ -f $dmg ]]; then
        rclone copyto "$dmg" "$dest/updates/ThUNER-latest.dmg" --header-upload "Cache-Control: public, max-age=300" -q
        echo "Latest disk image: ${dmg:t} (updates/ThUNER-latest.dmg)"
        # The page people download from is on the Stoop site: point its button at this disk image, now that
        # it's uploaded (with STOOP_SITE set; the token as Scripts/point-stoop-page.py says).
        if [[ -n ${STOOP_SITE:-} ]]; then
          STOOP_SITE=$STOOP_SITE STOOP_PAGE=${STOOP_PAGE:-/software/thuner} \
            STOOP_KEYCHAIN_ITEM=${STOOP_KEYCHAIN_ITEM:-stoop-mcp} \
            Scripts/point-stoop-page.py "${STOOP_PAGE:-/software/thuner}/updates/${dmg:t}"
        fi
      fi
    fi
  )
  echo "Uploaded release files to $DOWNLOADS_BUCKET/thuner"
fi
