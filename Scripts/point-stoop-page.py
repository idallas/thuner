#!/usr/bin/env python3
"""Points the download button on ThUNER's page on a Stoop site at a release.

    Scripts/point-stoop-page.py /software/thuner/updates/ThUNER-0.15.1.dmg

Run by Scripts/deploy-website.sh once the disk image is uploaded. The site (STOOP_SITE, e.g.
https://example.com) and page (STOOP_PAGE, default /software/thuner) come from Scripts/config.local.sh;
the site API token from STOOP_TOKEN, else the login keychain (item STOOP_KEYCHAIN_ITEM, default
stoop-mcp). A token limited to the page's section with "Write pages" is enough.

The button is the item in a Links block whose visitor-statistics event is "Download ThUNER" (else
whose label starts with "Download"). Nothing else on the page changes; the page is only written when
the address is different.
"""
import json
import os
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

EVENT = "Download ThUNER"
BLOCK_KEYS = ("type", "width", "joined", "style", "anchor", "config")


def fail(message):
    sys.exit(f"error: {message}")


def token():
    if os.environ.get("STOOP_TOKEN"):
        return os.environ["STOOP_TOKEN"]
    item = os.environ.get("STOOP_KEYCHAIN_ITEM") or "stoop-mcp"
    found = subprocess.run(["security", "find-generic-password", "-s", item, "-w"],
                           capture_output=True, text=True)
    if found.returncode != 0 or not found.stdout.strip():
        fail(f"no Stoop API token: set STOOP_TOKEN, or save one in the login keychain as {item}")
    return found.stdout.strip()


def call(method, url, key, body=None):
    request = urllib.request.Request(url, method=method, headers={"Authorization": f"Bearer {key}"})
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, data, timeout=30) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        detail = error.read().decode(errors="replace")[:300]
        fail(f"{method} {url}: HTTP {error.code} {detail}")


def main():
    if len(sys.argv) != 2:
        fail("usage: Scripts/point-stoop-page.py <download address>")
    target = sys.argv[1]
    site = (os.environ.get("STOOP_SITE") or "").rstrip("/")
    if not site:
        fail("set STOOP_SITE in Scripts/config.local.sh")
    path = os.environ.get("STOOP_PAGE") or "/software/thuner"
    api = f"{site}/api/site/v1"
    key = token()

    pages = call("GET", f"{api}/pages?path={urllib.parse.quote(path)}", key).get("items", [])
    if len(pages) != 1:
        fail(f"no page at {path} on {site}")
    page = call("GET", f"{api}/pages/{pages[0]['id']}", key)

    buttons = [item for block in page["blocks"] if block["type"] == "links"
               for item in block["config"].get("items", []) if item.get("event") == EVENT]
    if not buttons:
        buttons = [item for block in page["blocks"] if block["type"] == "links"
                   for item in block["config"].get("items", [])
                   if item.get("label", "").startswith("Download")]
    if len(buttons) != 1:
        fail(f"expected one download button on {path}, found {len(buttons)}")
    if buttons[0]["url"] == target:
        print(f"{site}{path}: the download button already points at {target}")
        return
    before = buttons[0]["url"]
    buttons[0]["url"] = target
    blocks = [{k: block[k] for k in BLOCK_KEYS if k in block} for block in page["blocks"]]
    call("PATCH", f"{api}/pages/{page['id']}", key, {"blocks": blocks})
    print(f"{site}{path}: download button {before} → {target}")


if __name__ == "__main__":
    main()
