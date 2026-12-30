#!/bin/bash
# Builds "Keepalive Hotspot.app". DON'T run this for a normal release: a new
# binary is a new app for macOS, and every user has to click Allow again.
# The built app is committed; build.sh copies it as it is.
set -e
cd "$(dirname "$0")"
APP="Keepalive Hotspot.app"
if [ -d "$APP" ] && [ "$1" != "--replace" ]; then
    echo "Already built. Replacing it resets every user's Location permission: use --replace if you mean it."; exit 1
fi
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -target arm64-apple-macos13.0 main.swift ../HotspotPasswords.swift \
    -framework AppKit -framework CoreLocation -framework CoreWLAN \
    -o "$APP/Contents/MacOS/KeepaliveHotspot"
cp ../AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
WHY="macOS shows Wi-Fi names only to apps with this permission, and Keepalive needs your hotspot's name to join it. Your location is never read or stored."
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>KeepaliveHotspot</string>
    <key>CFBundleIdentifier</key><string>com.rollingsquare.keepalive.hotspot</string>
    <key>CFBundleName</key><string>Keepalive Hotspot</string>
    <key>CFBundleDisplayName</key><string>Keepalive Hotspot</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSUIElement</key><true/>
    <key>NSLocationUsageDescription</key><string>$WHY</string>
    <key>NSLocationWhenInUseUsageDescription</key><string>$WHY</string>
</dict>
</plist>
PLIST
codesign --force -s - "$APP"
codesign -dvvv "$APP" 2>&1 | sed -n 's/^CDHash=//p' > cdhash.txt
echo "Built $APP ($(cat cdhash.txt))"
