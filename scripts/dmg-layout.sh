#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Writes Resources/dmg/DS_Store: the disk image window's size, its picture and where the icons sit. Only needed when
# those change (the release just copies the file in, so it has nothing to install). Needs uv, for dmgbuild.
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d)
trap 'hdiutil detach -quiet "$T/mnt" 2>/dev/null || true; rm -rf "$T"' EXIT
mkdir -p "$T/Nightkite.app" "$T/mnt"
cat > "$T/settings.py" <<PY
files = ["$T/Nightkite.app"]
symlinks = {"Applications": "/Applications"}
background = "$PWD/Resources/dmg/background.tiff"  # at .background.tiff in the image
window_rect = ((320, 240), (660, 452))  # the picture, and Finder's title bar
icon_locations = {
    "Nightkite.app": (170, 190), "Applications": (490, 190),
    # For people who show hidden files: out of sight, below the window.
    ".background.tiff": (170, 900), ".VolumeIcon.icns": (490, 900),
}
icon_size, text_size = 128, 13
default_view = "icon-view"
show_status_bar = show_tab_view = show_toolbar = show_pathbar = show_sidebar = False
hide_extensions = ["Nightkite.app"]
PY
uvx --from dmgbuild==2.0.0 dmgbuild -s "$T/settings.py" Nightkite "$T/layout.dmg"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$T/mnt" "$T/layout.dmg"
cp "$T/mnt/.DS_Store" Resources/dmg/DS_Store
