#!/bin/bash
# Release Keepalive: builds, zips, publishes a GitHub release the in-app
# updater picks up. ALWAYS release with this script, never bare build.sh.
# Usage: ./release.sh 0.2
set -e
cd "$(dirname "$0")"

V="$1"
[ -z "$V" ] && { echo "Usage: ./release.sh <version>  e.g. ./release.sh 0.2"; exit 1; }

KEEPALIVE_VERSION="$V" ./build.sh

cd build
rm -f Keepalive.zip Keepalive.dmg
ditto -c -k --keepParent Keepalive.app Keepalive.zip

# DMG for the landing download: open -> drag to Applications
rm -rf dmgroot && mkdir dmgroot
ditto Keepalive.app dmgroot/Keepalive.app
ln -s /Applications dmgroot/Applications
hdiutil create -volname "Keepalive" -srcfolder dmgroot -ov -format UDZO Keepalive.dmg -quiet
rm -rf dmgroot
cd ..

gh release create "v$V" build/Keepalive.zip build/Keepalive.dmg \
    --repo lorenzofilibertoferraris/keepalive \
    --title "Keepalive $V" \
    --notes "Keepalive $V"
echo "Released v$V"
