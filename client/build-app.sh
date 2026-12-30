#!/bin/bash
# Builds client/dist/moonwalk.app with the server inside. usage: client/build-app.sh [release|debug] [dmg]
# With dmg also client/dist/Moonwalk.dmg, for a Mac without our tools: its app has uv inside.
# For everybody's Mac: MOONWALK_SIGN_IDENTITY="Developer ID Application: NAME (TEAM)" MOONWALK_NOTARY=PROFILE client/build-app.sh release dmg
# signs for Apple, has the app and the dmg notarized and checks both. PROFILE is made once with: xcrun notarytool store-credentials PROFILE
# MOONWALK_NOTARY_KEYCHAIN is the keychain with PROFILE, if it is not in the login keychain.
# With MOONWALK_FEED=URL and MOONWALK_UPDATE_KEY=PUBLIC-KEY the app updates itself from that feed, see appcast.sh.
# Signing identity resolution:
#   1. MOONWALK_SIGN_IDENTITY if set (use "-" to force ad-hoc signing)
#   2. Auto-detected "Moonwalk Dev" code-signing certificate in the user's login keychain
#   3. Fallback to ad-hoc "-" (macOS re-prompts permissions after rebuilds; run client/setup-dev-cert.sh once to keep them)
set -euo pipefail
cd "$(dirname "$0")"

resolve_sign_identity() {
  if [ -n "${MOONWALK_SIGN_IDENTITY:-}" ]; then
    printf '%s\n' "$MOONWALK_SIGN_IDENTITY"
    return
  fi
  local identities
  if [ "${MOONWALK_SIGN_IDENTITY_LIST+set}" = "set" ]; then
    identities=$MOONWALK_SIGN_IDENTITY_LIST
  else
    identities=$(security find-identity -v -p codesigning 2>/dev/null || true)
  fi
  if printf '%s\n' "$identities" | grep -v 'CSSMERR_\|REVOKED' | grep -Fq '"Moonwalk Dev"'; then
    printf '%s\n' "Moonwalk Dev"
  else
    printf '%s\n' "-"
  fi
}

if [ "${1:-}" = "--print-sign-identity" ]; then
  resolve_sign_identity
  exit 0
fi

CONFIG=${1:-release}
APP=dist/moonwalk.app
swift build -c "$CONFIG" --product moonwalk
BIN=$(swift build -c "$CONFIG" --show-bin-path)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
C=$TMP/moonwalk.app/Contents
mkdir -p "$C/MacOS" "$C/Frameworks" "$C/Resources/server"
cp "$BIN/moonwalk" "$C/MacOS/moonwalk"
[ "$CONFIG" = debug ] || strip -S "$C/MacOS/moonwalk" 2>/dev/null  # the paths of this Mac
for r in $(otool -l "$C/MacOS/moonwalk" | awk '/LC_RPATH/ {getline; getline; print $2}'); do
  install_name_tool -delete_rpath "$r" "$C/MacOS/moonwalk" 2>/dev/null
done
install_name_tool -add_rpath @executable_path/../Frameworks "$C/MacOS/moonwalk" 2>/dev/null
cp -R "$BIN/WebRTC.framework" "$C/Frameworks/"
W=$C/Frameworks/WebRTC.framework
rm -rf "$W/Versions/A/Headers" "$W/Versions/A/Modules" "$W/Headers" "$W/Modules"
if [ "$(lipo -archs "$W/Versions/A/WebRTC")" != "$(uname -m)" ]; then
  lipo -thin "$(uname -m)" "$W/Versions/A/WebRTC" -output "$TMP/WebRTC" && mv "$TMP/WebRTC" "$W/Versions/A/WebRTC"
fi
cp -R "$BIN/Sparkle.framework" "$C/Frameworks/"
S=$C/Frameworks/Sparkle.framework
rm -rf "$S"/{,Versions/B/}{Headers,Modules,PrivateHeaders,XPCServices}  # the services are for sandboxed apps
for f in $(cd ../server && ls *.py *.html pyproject.toml uv.lock | grep -v '^test_\|^conftest'); do cp "../server/$f" "$C/Resources/server/$f"; done
cp .build/checkouts/WebRTC/LICENSE.md "$C/Resources/WebRTC-LICENSE.md"
cp .build/checkouts/Sparkle/LICENSE "$C/Resources/Sparkle-LICENSE"
cp ../LICENSE ../THIRD_PARTY.md whats-new.txt "$C/Resources/"
cat Sources/MoonwalkClient/Figure.swift icon.swift > "$TMP/icon.swift"
swift "$TMP/icon.swift" "$TMP/Icon.xcassets"
xcrun actool "$TMP/Icon.xcassets" --compile "$C/Resources" --platform macosx --minimum-deployment-target 26.0 \
  --app-icon AppIcon --output-partial-info-plist "$TMP/icon.plist" >/dev/null
cat > "$C/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>moonwalk</string>
  <key>CFBundleExecutable</key><string>moonwalk</string>
  <key>CFBundleIdentifier</key><string>local.moonwalk.app</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.1</string>
  <key>CFBundleVersion</key><string>$((1000 + $(git rev-list --count HEAD)))</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSMicrophoneUsageDescription</key><string>moonwalk listens while you talk to it. Speech is turned into text on this Mac.</string>
  <key>NSCameraUsageDescription</key><string>moonwalk opens the camera when you ask for something that needs it. To follow your hands, the pictures stay on this Mac. When Claude looks through the camera, pictures are sent to Claude. moonwalk keeps none of them.</string>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
if [ -n "${MOONWALK_FEED:-}" ]; then
  for k in SUFeedURL="$MOONWALK_FEED" SUPublicEDKey="$MOONWALK_UPDATE_KEY"; do plutil -insert "${k%%=*}" -string "${k#*=}" "$C/Info.plist"; done
  for k in SUEnableAutomaticChecks SUAutomaticallyUpdate SUVerifyUpdateBeforeExtraction SURequireSignedFeed SURequireFeedBundleIdentifier; do
    plutil -insert "$k" -bool YES "$C/Info.plist"
  done
  plutil -insert SUAllowsPackageUpdates -bool NO "$C/Info.plist"
fi
if [ "${2:-}" = dmg ]; then
  UV=0.14.0
  curl -fsSL "https://github.com/astral-sh/uv/releases/download/$UV/uv-aarch64-apple-darwin.tar.gz" -o "$TMP/uv.tar.gz"
  echo "9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1  $TMP/uv.tar.gz" | shasum -a 256 -c -
  mkdir "$C/Helpers"
  tar -xzf "$TMP/uv.tar.gz" -C "$C/Helpers" --strip-components 1 uv-aarch64-apple-darwin/uv  # keeps its maker's signature
  for l in APACHE MIT; do curl -fsSL "https://raw.githubusercontent.com/astral-sh/uv/$UV/LICENSE-$l" -o "$C/Resources/uv-LICENSE-$l"; done
  shasum -a 256 -c - <<EOF
c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4  $C/Resources/uv-LICENSE-APACHE
1cc45f0d9906624c92d834f7890c75f1f6fc6e5216743a8a26cb089dd0ca72b3  $C/Resources/uv-LICENSE-MIT
EOF
  # Python packages stay out of the dmg: PyAV has GPL parts inside.
  FOUND=$(find "$C" -name site-packages -o -name '*.dist-info' -o -name '*.whl' -o -name '*.so' -o -name '*.dylib')
  [ -z "$FOUND" ] || { echo "Python packages in the app, no dmg built:"; echo "$FOUND"; exit 1; } >&2
fi
SIGN=$(resolve_sign_identity)
echo "signing with identity: $SIGN"
APPLE= RIGHTS=
case $SIGN in "Developer ID "*) APPLE="--timestamp --options runtime" RIGHTS="--entitlements moonwalk.entitlements";; esac
notarize() {  # an app or a dmg; without MOONWALK_NOTARY nothing is sent
  [ -n "${MOONWALK_NOTARY:-}" ] || return 0
  local file=$1 id login=(--keychain-profile "$MOONWALK_NOTARY" ${MOONWALK_NOTARY_KEYCHAIN:+--keychain "$MOONWALK_NOTARY_KEYCHAIN"})
  [ ! -d "$1" ] || { file=$TMP/app.zip; ditto -c -k --keepParent "$1" "$file"; }
  xcrun notarytool submit "$file" "${login[@]}" --wait | tee "$TMP/notary.txt" || true  # the log says why it was refused
  id=$(awk '$1 == "id:" {print $2; exit}' "$TMP/notary.txt")
  [ -n "$id" ]
  xcrun notarytool log "$id" "${login[@]}"
  grep -q "status: Accepted" "$TMP/notary.txt"
  xcrun stapler staple "$1"
  xcrun stapler validate "$1"
}
for f in "$W" "$S/Versions/B/Autoupdate" "$S/Versions/B/Updater.app" "$S"; do codesign --force --sign "$SIGN" $APPLE "$f"; done
codesign --force --sign "$SIGN" $APPLE $RIGHTS "$TMP/moonwalk.app"
codesign --verify --deep --strict "$TMP/moonwalk.app"
notarize "$TMP/moonwalk.app"
[ -z "${MOONWALK_NOTARY:-}" ] || spctl --assess --type execute -vv "$TMP/moonwalk.app"
mkdir -p dist
rm -rf "$APP"
mv "$TMP/moonwalk.app" "$APP"
echo "built $PWD/$APP ($(du -sh "$APP" | cut -f1))"
if [ "${2:-}" = dmg ]; then
  mkdir -p "$TMP/dmg/.background" "$TMP/mount"
  cp -R "$APP" "$TMP/dmg/"
  ln -s /Applications "$TMP/dmg/Applications"
  cp installer-window.png "$TMP/dmg/.background/window.png"
  # The window's layout names its background by file number, so it is written into the mounted image.
  hdiutil create -quiet -volname Moonwalk -fs HFS+ -srcfolder "$TMP/dmg" -format UDRW "$TMP/draft.dmg"
  trap 'hdiutil detach -quiet -force "$TMP/mount" || true; rm -rf "$TMP"' EXIT
  hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$TMP/mount" "$TMP/draft.dmg"
  python3 installer-window.py "$TMP/mount"
  rm -rf "$TMP/mount/.fseventsd"
  hdiutil detach -quiet "$TMP/mount" || hdiutil detach -quiet -force "$TMP/mount"
  trap 'rm -rf "$TMP"' EXIT
  hdiutil convert -quiet "$TMP/draft.dmg" -format UDZO -o "$TMP/Moonwalk.dmg"
  [ -z "$APPLE" ] || codesign --sign "$SIGN" --timestamp "$TMP/Moonwalk.dmg"
  notarize "$TMP/Moonwalk.dmg"
  [ -z "${MOONWALK_NOTARY:-}" ] || spctl --assess --type open --context context:primary-signature -vv "$TMP/Moonwalk.dmg"
  mv "$TMP/Moonwalk.dmg" dist/
  echo "built $PWD/dist/Moonwalk.dmg ($(du -h dist/Moonwalk.dmg | cut -f1))"
fi
