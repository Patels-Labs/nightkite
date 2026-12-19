#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# dmg.sh <Nightkite.app> <out.dmg>: the disk image, its window laid out (scripts/dmg-background.swift, dmg-layout.sh) and
# the volume wearing Nightkite's icon. Not signed: build.sh does that.
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d)
trap 'hdiutil detach -quiet -force "$T/mnt" 2>/dev/null || true; rm -rf "$T"' EXIT
mkdir "$T/files" "$T/mnt"
cp -R "$1" "$T/files/Nightkite.app"
ln -s /Applications "$T/files/Applications"
cp Resources/dmg/background.tiff "$T/files/.background.tiff"
cp Resources/dmg/DS_Store "$T/files/.DS_Store"
cp "$1/Contents/Resources/Nightkite.icns" "$T/files/.VolumeIcon.icns"
# Writable first: the flag that shows the volume's icon can only be set once it's mounted.
hdiutil create -quiet -volname Nightkite -srcfolder "$T/files" -fs HFS+ -format UDRW "$T/rw.dmg"
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$T/mnt" "$T/rw.dmg"
SetFile -a C "$T/mnt"
# A volume this new is often still busy (Spotlight looks at it).
for _ in {1..5}; do hdiutil detach -quiet "$T/mnt" && break; sleep 1; done
mount | grep -q "$T/mnt" && hdiutil detach -quiet -force "$T/mnt"
rm -f "$2"
hdiutil convert -quiet "$T/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "$2"
