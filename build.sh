#!/bin/bash
# Build Keepalive.app — flat swiftc build, ad-hoc signed.
# Usage: ./build.sh            (version from ONAIR-style env: KEEPALIVE_VERSION)
set -e
cd "$(dirname "$0")"

V="${KEEPALIVE_VERSION:-0.1}"
APP="build/Keepalive.app"
BIN="$APP/Contents/MacOS"
RES="$APP/Contents/Resources"

rm -rf "$APP"
mkdir -p "$BIN" "$RES"

swiftc -O -parse-as-library \
    -target arm64-apple-macos13.0 \
    KeepaliveApp.swift StatusIcon.swift StayAwake.swift KeepAwake.swift \
    OfflineAlert.swift HotspotFallback.swift HotspotJoin.swift HotspotPasswords.swift HotspotSetup.swift Updater.swift Heartbeat.swift Log.swift \
    -framework SwiftUI -framework AppKit -framework Network \
    -framework IOKit -framework ServiceManagement -framework CoreImage -framework CoreWLAN \
    -o "$BIN/Keepalive"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Keepalive</string>
    <key>CFBundleIdentifier</key><string>com.rollingsquare.keepalive</string>
    <key>CFBundleName</key><string>Keepalive</string>
    <key>CFBundleDisplayName</key><string>Keepalive</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$V</string>
    <key>CFBundleVersion</key><string>$V</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

cp AppIcon.icns "$RES/AppIcon.icns"

# Bundle cloned-voice clips (if present on this Mac) so every install speaks
# with the same voice. Only the 3 alert WAVs — never the voice sample itself.
mkdir -p "$RES/voice"
cp "$HOME/Library/Application Support/OnAir/voice/"voice-*.wav "$RES/voice/" 2>/dev/null || true
cp "$HOME/Library/Application Support/Keepalive/voice/"voice-*.wav "$RES/voice/" 2>/dev/null || true

# The hotspot helper goes in exactly as committed: any change to it would reset
# every user's Location permission (so no --deep below, it would re-sign it).
mkdir -p "$APP/Contents/Helpers"
ditto "helper/Keepalive Hotspot.app" "$APP/Contents/Helpers/Keepalive Hotspot.app"
codesign --force -s - "$APP"
codesign --verify --deep --strict "$APP"
GOT="$(codesign -dvvv "$APP/Contents/Helpers/Keepalive Hotspot.app" 2>&1 | sed -n 's/^CDHash=//p')"
[ "$GOT" = "$(cat helper/cdhash.txt)" ] || { echo "ERROR: the hotspot helper changed"; exit 1; }
echo "Built $APP (v$V)"
