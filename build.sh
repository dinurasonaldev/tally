#!/bin/bash
# Builds Tally.app next to this script.
set -euo pipefail
cd "$(dirname "$0")"
STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Tally.app"; mkdir -p "$APP/Contents/MacOS"
compile() { xcrun swiftc -O "$@" -o "$APP/Contents/MacOS/Tally" app/main.swift; }
# This Mac's default SDK can be newer than its Swift compiler, so fall back to the other installed ones.
if ! compile 2>"$STAGE/log"; then
  ok=""
  for sdk in $(ls -rd "$(xcode-select -p)"/SDKs/MacOSX[0-9]*.sdk 2>/dev/null); do
    compile -sdk "$sdk" 2>"$STAGE/log2" && { ok=1; break; }
  done
  [ -n "$ok" ] || { cat "$STAGE/log2" "$STAGE/log" 2>/dev/null | grep -A4 "error:" | head -60; exit 1; }
fi
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.tally</string>
  <key>CFBundleName</key><string>Tally</string>
  <key>CFBundleExecutable</key><string>Tally</string>
  <key>CFBundleIconFile</key><string>Tally</string>
  <key>NSAppleEventsUsageDescription</key><string>Lets the arrow button open the exact Terminal tab a session is in. Tally only checks which tab is selected and selects tabs.</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
PLIST
# App icon
SET="$STAGE/Tally.iconset"; mkdir -p "$SET" "$APP/Contents/Resources"
for s in 16 32 128 256 512; do
  sips -z $s $s app/icon.png --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) app/icon.png --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o "$APP/Contents/Resources/Tally.icns"
codesign --force --sign - "$APP" 2>/dev/null
codesign --verify "$APP"
rm -rf Tally.app && mv "$APP" Tally.app
echo "Built Tally.app"
