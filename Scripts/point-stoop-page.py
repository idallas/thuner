#!/usr/bin/env python3
"""Points the download links on ThUNER's pages on a Stoop site at a release.

    Scripts/point-stoop-page.py /software/thuner/updates/ThUNER-0.15.1.dmg

Run by Scripts/deploy-website.sh once the disk image is uploaded. The site (STOOP_SITE, e.g.
https://example.com) and page (STOOP_PAGE, default /software/thuner) come from Scripts/config.local.sh;
the site API token from STOOP_TOKEN, else the login keychain (item STOOP_KEYCHAIN_ITEM, default
stoop-mcp). A token limited to the page's section with "Write pages" is enough.

The download links are the items in Links blocks whose visitor-statistics event is "Download ThUNER"
(else whose label starts with "Download"): the overview's button and the Download item in ThUNER's own
menu at the top of each page. Every one is pointed at the release, on the page and on its subpages
(the guide, integrations). Nothing else changes; a page is only written when an address is different.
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
    # The page and its subpages: each has the Download item in ThUNER's menu.
    listed = call("GET", f"{api}/pages?limit=200", key).get("items", [])
    ids = [pages[0]["id"]] + [p["id"] for p in listed
                              if p.get("path", "").startswith(path + "/") and p["id"] != pages[0]["id"]]
    found = 0
    for page_id in ids:
        page = call("GET", f"{api}/pages/{page_id}", key)
        where = page.get("path", page_id)
        links = [item for block in page["blocks"] if block["type"] == "links"
                 for item in block["config"].get("items", [])]
        buttons = [item for item in links if item.get("event") == EVENT] or \
                  [item for item in links if item.get("label", "").startswith("Download")]
        found += len(buttons)
        stale = [item for item in buttons if item["url"] != target]
        if not stale:
            if buttons:
                print(f"{site}{where}: {len(buttons)} download link(s) already point at {target}")
            continue
        for item in stale:
            item["url"] = target
        blocks = [{k: block[k] for k in BLOCK_KEYS if k in block} for block in page["blocks"]]
        call("PATCH", f"{api}/pages/{page['id']}", key, {"blocks": blocks})
        print(f"{site}{where}: {len(stale)} download link(s) → {target}")
    if found == 0:
        fail(f"no download button on {path}")

if __name__ == "__main__":
    main()
