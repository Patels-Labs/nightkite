#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Records the videos of Nightkite's first launch, into build/demo:
#   scripts/demo/record.sh build/Nightkite.app
#     Nightkite onboarding   the whole welcome, with a cursor, captions and an end card
#     Nightkite opening      only the kite flying in
# Each as a .mov and a small .mp4. It runs a copy of the app with its own ID and a stand-in home, so your settings,
# sessions and open Nightkite aren't touched; only that copy and the wallpaper are filmed. It takes the screen and the
# mouse for about a minute, starting once you've left both alone for 30 seconds; using it stops the take, and it tries again (three times).
# Needs ffmpeg, and Screen Recording and Accessibility allowed for the app you run it from. The main display must be
# 1680 x 1050 points. `KEEP=1` uses the last take again, to change only the edit.
set -euo pipefail
cd "${0:A:h}/../.."
APP=${1:?"which Nightkite.app?"}; APP=${APP:A}
O=$PWD/build/demo; H=$O/h; B=$O/bin; ID=com.heetpatel.nightkite.demo
SOCKET="$H/Library/Application Support/Nightkite/loomd.sock"
(( ${#SOCKET} <= 103 )) || { echo "This checkout is too deep for the stand-in home's socket: $SOCKET" >&2; exit 1; }
mkdir -p $B $H/Projects "$H/Library/Application Support/Code/User/globalStorage"
for t in rec drive render score; do [[ $B/$t -nt scripts/demo/$t.swift ]] || swiftc -O -suppress-warnings -o $B/$t scripts/demo/$t.swift; done

if [[ -z "${KEEP:-}" ]]; then
  # The stand-in home: two projects, one of them in VS Code's recent list for the welcome to find.
  [[ -d $H/Projects/Nightkite ]] || { git clone -q --no-local . $H/Projects/Nightkite; git -C $H/Projects/Nightkite remote remove origin; }
  [[ -d $H/Projects/Serenity ]] || { git clone -q ~/Development/Serenity $H/Projects/Serenity; git -C $H/Projects/Serenity remote remove origin 2>/dev/null || true; }
  print -r -- '{"lastKnownMenubarData":{"menus":{"File":{"items":[{"label":"Open Recent","submenu":{"items":[{"id":"openRecentFolder","uri":{"path":"'$H/Projects/Nightkite'","scheme":"file"}}]}}]}}}}' > "$H/Library/Application Support/Code/User/globalStorage/storage.json"
  rm -rf "$H/Library/Application Support/Nightkite" "$H/Library/Application Support/Loom"

  rm -rf $O/Nightkite.app; cp -R $APP $O/Nightkite.app
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $ID" $O/Nightkite.app/Contents/Info.plist
  /usr/libexec/PlistBuddy -c "Delete :SUPublicEDKey" $O/Nightkite.app/Contents/Info.plist 2>/dev/null || true  # it never looks for updates
  SIGN=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
  codesign --force --sign "${SIGN:--}" $O/Nightkite.app/Contents/Helpers/loomd
  codesign --force --sign "${SIGN:--}" $O/Nightkite.app

  # The copy and its core, and nothing else; gone before its folder is cleared.
  quit() { pkill -f "^$O/Nightkite.app/" || return 0; for i in {1..50}; do pgrep -qf "^$O/Nightkite.app/" || return 0; sleep 0.1; done; pkill -9 -f "^$O/Nightkite.app/" || true; }
  cleanup() { touch $O/stop; quit; defaults delete $ID 2>/dev/null || true; }
  trap cleanup EXIT
  trap 'exit 130' INT TERM  # cleans up on the way out
  idle() { ioreg -c IOHIDSystem -d 4 -r | awk '/HIDIdleTime/ {print int($NF / 1000000000); exit}'; }
  [[ -n "$(idle)" ]] || { echo "Can't tell whether the Mac is in use"; exit 1; }
  for try in 1 2 3; do
    echo "Waiting for the mouse and keyboard to be still for 30 seconds…"
    while (( $(idle) < 30 )); do sleep 1; done
    rm -rf $O/stop $O/take.mov $O/rec.log $O/cursor.log "$H/Library/Application Support/Nightkite"
    $B/rec $O/take.mov $O/stop > $O/rec.log 2>&1 & REC=$!
    for i in {1..100}; do grep -q recording $O/rec.log && break; kill -0 $REC 2>/dev/null || break; sleep 0.1; done
    grep -q recording $O/rec.log || { cat $O/rec.log; exit 1; }
    ok=1; $B/drive $O/rec.log $O/cursor.log $O/Nightkite.app/Contents/MacOS/Nightkite $H $ID || ok=0
    touch $O/stop; wait $REC
    (( ok )) && break
    quit
    (( try < 3 )) || { echo "Interrupted three times; run it again when the Mac is free."; exit 1; }
  done
  cleanup; trap - EXIT INT TERM
fi

"$(dirname "$(xcode-select -p)")/Applications/Icon Composer.app/Contents/Executables/ictool" Resources/Nightkite.icon --export-image --output-file $O/icon.png --platform macOS --rendition Default --width 600 --height 600 --scale 1 > /dev/null

video() {  # video <walkthrough|opening> <name>
  $B/render $1 $O/take.mov $O/cursor.log $O/cut.mov $O/icon.png > $O/render.log
  local f=(${=$(grep '^cut ' $O/render.log)}); local start=$f[2] end=$f[3] card=$f[4] hello=$f[5]; local len=$(( end - start ))
  local take="[1:a]atrim=$start:$end,asetpts=PTS-STARTPTS"
  if [[ $1 == walkthrough ]]; then
    $B/score $O/cursor.log $O/score.wav $start $end $card $(( hello + 0.5 ))
    ffmpeg -v error -y -i $O/cut.mov -i $O/take.mov -i $O/score.wav -filter_complex "$take,afade=t=out:st=$(( card - start )):d=1[t];[t][2:a]amix=inputs=2:normalize=0:duration=longest[a]" -map 0:v -map "[a]" -c:v copy -c:a aac -b:a 192k -movflags +faststart "$O/$2.mov"
  else
    ffmpeg -v error -y -i $O/cut.mov -i $O/take.mov -filter_complex "$take,afade=t=out:st=$(( len - 1.2 )):d=1.2[a]" -map 0:v -map "[a]" -c:v copy -c:a aac -b:a 192k -movflags +faststart "$O/$2.mov"
  fi
  ffmpeg -v error -y -i "$O/$2.mov" -c:v libx264 -crf 23 -preset slow -pix_fmt yuv420p -c:a copy -movflags +faststart "$O/$2 (small).mp4"
  rm -f $O/cut.mov $O/score.wav
  echo "$2: $(ffprobe -v error -show_entries format=duration -of csv=p=0 "$O/$2.mov") s"
}
video walkthrough "Nightkite onboarding"
video opening "Nightkite opening"
