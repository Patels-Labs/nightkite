#!/bin/zsh
# Loom's CI, run on this Mac instead of a GitHub macOS runner (the repo stays private; no runner minutes).
# Same jobs as Glint/Cubby's dmg.yml:
#   ./build.sh           test + build Rust and Release app, sign (Apple Development, else ad hoc), self-test both
#   ./build.sh run       the same, then launch it
#   ./build.sh release   Developer ID + hardened runtime, self-test, DMG, notarize, staple → build/Loom-<version>.dmg
# Notarization uses the notarytool keychain profile "notary" (same as Glint); override with NOTARY_PROFILE.
set -euo pipefail
cd "${0:A:h}"
MODE="${1:-}"

# Rust first: the daemon's tests (real shells on a temp socket) gate the build. Then the Swift client's,
# which talk to a real debug loomd. The Xcode build itself compiles loomd into Contents/Helpers.
cargo test --locked --workspace -q
cargo build --locked -p loomd -q
python3 scripts/acknowledgements.py --check   # Settings → Acknowledgements lists what loomd really ships
swift test --package-path Packages/Shuttle -q 2>&1 | grep -E "error|failed|passed after" | tail -3
swift test --package-path Packages/Phone -q 2>&1 | grep -E "error|failed|passed after" | tail -3   # the iPhone app's model, against a real loomd

[[ project.yml -nt Loom.xcodeproj/project.pbxproj ]] && xcodegen -q
xcodebuild -project Loom.xcodeproj -scheme Loom -configuration Release -derivedDataPath build/DerivedData -destination 'generic/platform=macOS' \
  CODE_SIGNING_ALLOWED=NO build -quiet 2> >(grep -v -e "AppIntents" -e "\[MT\]" >&2)
APP=build/Loom.app
rm -rf "$APP"
cp -R build/DerivedData/Build/Products/Release/Loom.app "$APP"
# The iPhone app, built for a device (it links the Rust core, built for the phone first). Running it on a phone is
# Xcode's job: pick the LoomPhone scheme and your iPhone.
xcodebuild -project Loom.xcodeproj -scheme LoomPhone -configuration Release -derivedDataPath build/PhoneData -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO build -quiet 2> >(grep -v -e "AppIntents" -e "\[MT\]" >&2)

# A stable identity keeps permission grants across rebuilds; release needs Developer ID for notarization.
KIND="Apple Development"; [[ "$MODE" == release ]] && KIND="Developer ID Application"
IDENTITY="${LOOM_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -v k="$KIND" 'index($0, k) {print $2; exit}')}"
if [[ "$MODE" == release ]]; then
  [[ -n "$IDENTITY" ]] || { echo "No Developer ID Application certificate in the keychain" >&2; exit 1; }
  SIGN=(codesign --force --options runtime --timestamp --sign "$IDENTITY")
else
  SIGN=(codesign --force --sign "${IDENTITY:--}")
fi
# Inside out: helpers, then the app.
"${SIGN[@]}" "$APP/Contents/Helpers/loomd"
"${SIGN[@]}" "$APP"
codesign --verify --deep --strict "$APP"
"$APP/Contents/Helpers/loomd" --self-test
"$APP/Contents/MacOS/Loom" --self-test
echo "Built $APP (signed: ${IDENTITY:-ad-hoc})"

if [[ "$MODE" == run ]]; then
  pkill -x Loom || true
  open "$APP"
fi

if [[ "$MODE" == release ]]; then
  VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")
  DMG="build/Loom-$VERSION.dmg"
  rm -rf build/dmg "$DMG"
  mkdir -p build/dmg
  cp -R "$APP" build/dmg/
  ln -s /Applications build/dmg/Applications
  hdiutil create -volname Loom -srcfolder build/dmg -ov -format UDZO "$DMG" >/dev/null
  rm -rf build/dmg
  codesign --force --timestamp --sign "$IDENTITY" "$DMG"

  AUTH=(--keychain-profile "${NOTARY_PROFILE:-notary}")
  # Upload, then poll: a long --wait dies on any network blip, and first submissions can take an hour.
  ID=$(xcrun notarytool submit "$DMG" "${AUTH[@]}" --output-format json | plutil -extract id raw -)
  echo "Submitted $DMG to Apple's notary service ($ID); waiting…"
  STATUS=""
  while [[ -z "$STATUS" || "$STATUS" == "In Progress" ]]; do
    sleep 30
    STATUS=$(xcrun notarytool info "$ID" "${AUTH[@]}" --output-format json 2>/dev/null | plutil -extract status raw - 2>/dev/null || true)
  done
  if [[ "$STATUS" != Accepted ]]; then
    echo "Notarization $STATUS:" >&2
    xcrun notarytool log "$ID" "${AUTH[@]}" >&2 || true
    exit 1
  fi
  xcrun stapler staple "$DMG"
  xcrun stapler staple "$APP"
  spctl --assess --type open --context context:primary-signature -v "$DMG"
  echo "Notarized $DMG"
fi
