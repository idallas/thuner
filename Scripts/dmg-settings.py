# dmgbuild settings for the website's disk image (see Scripts/make-dmg.sh):
#   dmgbuild -s Scripts/dmg-settings.py -D app=build/dmg-stage/ThUNER.app -D root=. "ThUNER" out.dmg
# The window shows Resources/dmg-background.png (from Scripts/render-dmg-background.swift); the icon positions
# match it.
import os.path

app = defines["app"]

format = "ULFO"
filesystem = "HFS+"
files = [app]
symlinks = {"Applications": "/Applications"}

background = os.path.join(defines.get("root", "."), "Resources/dmg-background.png")
window_rect = ((200, 160), (600, 400))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
icon_size = 96
text_size = 13
icon_locations = {
    os.path.basename(app): (150, 160),
    "Applications": (450, 160),
}
