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
rm -f Keepalive.zip
ditto -c -k --keepParent Keepalive.app Keepalive.zip
cd ..

gh release create "v$V" build/Keepalive.zip \
    --repo lorenzofilibertoferraris/keepalive \
    --title "Keepalive $V" \
    --notes "Keepalive $V"
echo "Released v$V"
