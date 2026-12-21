#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Nightkite's CI, run on this Mac instead of a GitHub macOS runner (the repo stays private; no runner minutes).
# Same jobs as Glint/Cubby's dmg.yml:
#   ./build.sh           test + build Rust and Release app, sign (Apple Development, else ad hoc), self-test both
#   ./build.sh run       the same, then launch it
#   ./build.sh phone     only the iPhone half: its model's tests and the app (CI builds it on a second runner)
#   ./build.sh release   Developer ID + hardened runtime, self-test, DMG, notarize, staple → build/Nightkite-<version>.dmg,
#                        then the Sparkle appcast and release notes (build/appcast.xml, build/notes.md)
#   PUBLISH=1 ./build.sh release   …and publishes the draft GitHub release v<version> with the DMG and appcast.
#                                  (.github/workflows/release.yml does this on GitHub when a release PR merges.)
#                        The draft and its tag come from merging release-please's PR; run this on that commit.
# Notarization uses the notarytool keychain profile "notary" (same as Glint); override with NOTARY_PROFILE, or (CI) give an
# App Store Connect API key: NOTARY_KEY (the .p8's path), NOTARY_KEY_ID, NOTARY_ISSUER.
# The appcast is signed with Sparkle's EdDSA key from the login keychain (made once with Sparkle's generate_keys).
set -euo pipefail
cd "${0:A:h}"
MODE="${1:-}"
REPO=Patels-Labs/nightkite
if [[ "$MODE" == release && "${PUBLISH:-}" == 1 ]]; then   # before the long build: is this really the release's commit?
  TAG="v$(sed -nE 's/^MARKETING_VERSION = ([0-9.]+).*/\1/p' Resources/Version.xcconfig)"
  git fetch -q --tags origin
  [[ "$(git rev-parse HEAD)" == "$(git rev-parse -q --verify "$TAG^{commit}")" ]] || { echo "HEAD isn't $TAG. Merge the release PR, then: git checkout $TAG && git submodule update" >&2; exit 1; }
  [[ -z "$(git status --porcelain --untracked-files=no)" ]] || { echo "Uncommitted changes (or submodules not at $TAG's commits)" >&2; exit 1; }
  [[ "$(gh release view "$TAG" --repo "$REPO" --json isDraft -q .isDraft)" == true ]] || { echo "$TAG has no draft release (already published?)" >&2; exit 1; }
fi
BUILD_NUMBER=$(git rev-list --count HEAD)   # rises with every release, as Sparkle needs

# The iPhone half: its model's tests (against a real debug nightd), then the app, built for a device (it links the
# Rust core, built for the phone first). Running it on a phone is Xcode's job: the NightkitePhone scheme. CI gives it
# a runner of its own (`./build.sh phone`, and NIGHTKITE_NO_PHONE=1 for the Mac half), so the two build at once.
phone() {
  swift test --package-path Packages/Phone -q 2>&1 | grep -E "error|failed|passed after" | tail -3
  [[ project.yml -nt Nightkite.xcodeproj/project.pbxproj ]] && xcodegen -q
  xcodebuild -project Nightkite.xcodeproj -scheme NightkitePhone -configuration Release -derivedDataPath build/PhoneData -destination 'generic/platform=iOS' \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" CODE_SIGNING_ALLOWED=NO build -quiet -showBuildTimingSummary 2> >(grep -v -e "AppIntents" -e "\[MT\]" >&2)
}
if [[ "$MODE" == phone ]]; then
  cargo build --locked -p nightd -q
  phone
  echo "Built the iPhone app"
  exit 0
fi

# Rust first: the daemon's tests (real shells on a temp socket) gate the build. Then the Swift client's,
# which talk to a real debug nightd. The Xcode build itself compiles nightd into Contents/Helpers.
cargo test --locked --workspace -q
cargo build --locked -p nightd -q
python3 scripts/acknowledgements.py --check   # Settings → Acknowledgements lists what nightd really ships
# Every source file says its license: Nightkite's Apache-2.0, NightKit's and nightkite-relay's (their own repos) MIT.
spdx() { (cd "$1" && git ls-files '*.swift' '*.rs' '*.metal' '*.sh' '*.py' '*.h' ':!Packages/NightKit' ':!core/nightkite-relay' | xargs grep -L "SPDX-License-Identifier: $2" | sed "s|^|$1/|") || true; }
MISSING=$(spdx . Apache-2.0; spdx Packages/NightKit MIT; spdx core/nightkite-relay MIT)
[[ -z "$MISSING" ]] || { echo "Add a 'SPDX-License-Identifier' comment line (Apache-2.0, or MIT in NightKit and nightkite-relay) to:"$'\n'"$MISSING" >&2; exit 1; }
swift test --package-path Packages/Shuttle -q 2>&1 | grep -E "error|failed|passed after" | tail -3

[[ project.yml -nt Nightkite.xcodeproj/project.pbxproj ]] && xcodegen -q
xcodebuild -project Nightkite.xcodeproj -scheme Nightkite -configuration Release -derivedDataPath build/DerivedData -destination 'generic/platform=macOS' ARCHS=arm64 \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" CODE_SIGNING_ALLOWED=NO build -quiet -showBuildTimingSummary 2> >(grep -v -e "AppIntents" -e "\[MT\]" >&2)
APP=build/Nightkite.app
rm -rf "$APP"
cp -R build/DerivedData/Build/Products/Release/Nightkite.app "$APP"
strip "$APP/Contents/MacOS/Nightkite" "$APP/Contents/Helpers/nightd"   # before signing; the symbols stay in the dSYM and target/release/nightd
[[ -n "${NIGHTKITE_NO_PHONE:-}" ]] || phone

# A stable identity keeps permission grants across rebuilds; release needs Developer ID for notarization.
KIND="Apple Development"; [[ "$MODE" == release ]] && KIND="Developer ID Application"
IDENTITY="${NIGHTKITE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -v k="$KIND" 'index($0, k) {print $2; exit}')}"
if [[ "$MODE" == release ]]; then
  [[ -n "$IDENTITY" ]] || { echo "No Developer ID Application certificate in the keychain" >&2; exit 1; }
  SIGN=(codesign --force --options runtime --timestamp --sign "$IDENTITY")
else
  SIGN=(codesign --force --sign "${IDENTITY:--}")
fi
# Inside out: helpers, then the app. Sparkle's XPC services are only for sandboxed apps, which Nightkite isn't.
SPK="$APP/Contents/Frameworks/Sparkle.framework"
rm -rf "$SPK/Versions/B/XPCServices" "$SPK/XPCServices"
for f in Sparkle Autoupdate Updater.app/Contents/MacOS/Updater; do   # as the app: no Intel half
  [[ "$(lipo -archs "$SPK/Versions/B/$f")" == arm64 ]] || lipo "$SPK/Versions/B/$f" -thin arm64 -output "$SPK/Versions/B/$f"
done
"${SIGN[@]}" "$SPK/Versions/B/Autoupdate" "$SPK/Versions/B/Updater.app"
"${SIGN[@]}" "$SPK"
"${SIGN[@]}" "$APP/Contents/Helpers/nightd"
"${SIGN[@]}" "$APP"
codesign --verify --deep --strict "$APP"
"$APP/Contents/Helpers/nightd" --self-test
"$APP/Contents/MacOS/Nightkite" --self-test
echo "Built $APP (signed: ${IDENTITY:-ad-hoc})"

if [[ "$MODE" == run ]]; then
  pkill -x Nightkite || true
  open "$APP"
fi

if [[ "$MODE" == release ]]; then
  VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")
  DMG="build/Nightkite-$VERSION.dmg"
  SYMS="$PWD/build/Nightkite-$VERSION-symbols.zip"; rm -f "$SYMS"   # keep it: this release's crash reports need it
  (cd build/DerivedData/Build/Products/Release && zip -qry "$SYMS" Nightkite.app.dSYM); zip -qj "$SYMS" target/release/nightd
  scripts/dmg.sh "$APP" "$DMG"
  codesign --force --timestamp --sign "$IDENTITY" "$DMG"

  AUTH=(--keychain-profile "${NOTARY_PROFILE:-notary}")
  [[ -n "${NOTARY_KEY:-}" ]] && AUTH=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
  # Upload, then poll: a long --wait dies on any network blip, and first submissions can take an hour.
  ID=$(xcrun notarytool submit "$DMG" "${AUTH[@]}" --output-format json | plutil -extract id raw -)
  echo "Submitted $DMG to Apple's notary service ($ID); waiting…"
  STATUS="" MISSES=0
  while [[ -z "$STATUS" || "$STATUS" == "In Progress" ]]; do
    sleep 30
    STATUS=$(xcrun notarytool info "$ID" "${AUTH[@]}" --output-format json 2>/dev/null | plutil -extract status raw - 2>/dev/null || true)
    # A blip is fine; ten unanswered polls in a row (five minutes) is a wrong key or no network, not a slow notary.
    if [[ -z "$STATUS" ]]; then (( ++MISSES < 10 )) || { echo "notarytool stopped answering about $ID" >&2; exit 1; }; else MISSES=0; fi
  done
  if [[ "$STATUS" != Accepted ]]; then
    echo "Notarization $STATUS:" >&2
    xcrun notarytool log "$ID" "${AUTH[@]}" >&2 || true
    exit 1
  fi
  xcrun stapler staple "$DMG"
  # Only the DMG ships, stapled above; the app's own ticket is a nicety. macOS refuses to write into an app it has seen
  # launched from this path (App Management), so a Mac you've run build/Nightkite.app on gets error 73 here.
  xcrun stapler staple "$APP" || echo "Couldn't staple $APP (the DMG is stapled; it's what ships)" >&2
  spctl --assess --type open --context context:primary-signature -v "$DMG"
  echo "Notarized $DMG"

  # Sparkle: an appcast with just this release, signed over the final (stapled) DMG, as Glint and Cubby do.
  BUILD=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist")
  MIN_OS=$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$APP/Contents/Info.plist")
  KEY=$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' "$APP/Contents/Info.plist" 2>/dev/null || true)
  if [[ -z "$KEY" ]]; then
    [[ "${PUBLISH:-}" == 1 ]] && { echo "PUBLISH=1 needs SPARKLE_PUBLIC_KEY in project.yml (there's no appcast without it)" >&2; exit 1; }
    echo "No SPARKLE_PUBLIC_KEY in project.yml: skipping the appcast (this build won't check for updates)." >&2
    exit 0
  fi
  SIGN_UPDATE=build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update
  # The private key: SPARKLE_KEY_FILE (CI), else the login keychain, account "nightkite" (generate_keys --account nightkite).
  KEYARG=(--account nightkite); [[ -n "${SPARKLE_KEY_FILE:-}" ]] && KEYARG=(--ed-key-file "$SPARKLE_KEY_FILE")
  SIG=$("$SIGN_UPDATE" "${KEYARG[@]}" "$DMG")
  TAG="v$VERSION"
  URL="https://github.com/$REPO/releases/download/$TAG/$(basename "$DMG")"
  NOTES_MD="release-notes/$VERSION.md"
  # Hand-written notes if there are any, else release-please's (less its PR and commit links), else none yet.
  if [[ -f "$NOTES_MD" ]]; then cp "$NOTES_MD" build/notes.md
  elif BODY=$(gh release view "$TAG" --repo "$REPO" --json body -q .body 2>/dev/null); then
    sed -E 's/,? \(\[[^]]*\]\([^)]*\)\)//g; s/^## .*/# Nightkite '"$VERSION"'/' <<<"$BODY" > build/notes.md
  else echo "# Nightkite $VERSION" > build/notes.md; fi
  NOTES=$(release-notes/render.sh build/notes.md)
  cat > build/appcast.xml <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Nightkite</title>
    <item>
      <title>Nightkite $VERSION</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>
      <description><![CDATA[$NOTES]]></description>
      <sparkle:fullReleaseNotesLink>https://github.com/$REPO/releases</sparkle:fullReleaseNotesLink>
      <enclosure url="$URL" $SIG type="application/octet-stream"/>
    </item>
  </channel>
</rss>
XML
  echo "Wrote build/appcast.xml and build/notes.md for $TAG"
  if [[ "${PUBLISH:-}" == 1 ]]; then
    gh release upload "$TAG" "$DMG" build/appcast.xml --repo "$REPO" --clobber
    gh release edit "$TAG" --repo "$REPO" --title "Nightkite $VERSION" --notes-file build/notes.md --draft=false --latest
  else
    echo "To publish: merge the release PR; GitHub's release workflow builds, notarizes and publishes it."
  fi
fi
