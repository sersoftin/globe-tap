#!/bin/sh
# Builds GlobeTap.app (arm64, macOS 27+) and GlobeTap.dmg, signed with the local "GlobeTap Local Signing" certificate
# so the Accessibility grant survives updates. Without it the build fails unless ALLOW_ADHOC=1.
set -eu
SRC=$(cd "$(dirname "$0")" && pwd)
OUT="$SRC/build"
APP="$OUT/GlobeTap.app"
LABEL=local.globe-tap
IDENTITY="GlobeTap Local Signing"
VERSION=1.0.0

rm -rf "$APP" "$OUT/dmg" "$OUT/GlobeTap.dmg"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Library/LaunchAgents"

cat >"$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>globe-tap</string>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleName</key><string>GlobeTap</string>
  <key>CFBundleDisplayName</key><string>GlobeTap</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>LSUIElement</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
EOF

# Login item for SMAppService (Settings > General > Login Items). The supervisor starts the agent.
cat >"$APP/Contents/Library/LaunchAgents/$LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>BundleProgram</key><string>Contents/MacOS/globe-tap</string>
  <key>ProgramArguments</key><array><string>Contents/MacOS/globe-tap</string><string>watch</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict></plist>
EOF

swiftc -O -swift-version 6 -default-isolation MainActor -warnings-as-errors -target arm64-apple-macos27 \
  -o "$APP/Contents/MacOS/globe-tap" "$SRC"/Sources/*.swift

# A keychain read error must not silently produce an ad-hoc build (it would lose the Accessibility grant on update).
IDS=$(security find-identity -p codesigning) || { echo "error: cannot read the keychain"; exit 1; }
if printf '%s\n' "$IDS" | grep -q "\"$IDENTITY\""; then SIGN="$IDENTITY"
elif [ "${ALLOW_ADHOC:-0}" = 1 ]; then echo "warning: ad-hoc signature (Accessibility must be re-granted after every update)"; SIGN=-
else echo "error: '$IDENTITY' not found; set ALLOW_ADHOC=1 to build with an ad-hoc signature"; exit 1; fi
codesign -f -s "$SIGN" --identifier "$LABEL" --options runtime "$APP"

mkdir -p "$OUT/dmg"
ditto "$APP" "$OUT/dmg/GlobeTap.app"
ln -s /Applications "$OUT/dmg/Applications"
hdiutil create -quiet -volname GlobeTap -srcfolder "$OUT/dmg" -ov -format ULFO "$OUT/GlobeTap.dmg"
rm -rf "$OUT/dmg"
[ "$SIGN" = - ] || codesign -f -s "$SIGN" "$OUT/GlobeTap.dmg"
echo "built: $OUT/GlobeTap.dmg"
