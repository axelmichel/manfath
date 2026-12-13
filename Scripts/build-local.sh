#!/usr/bin/env bash
# Build a Release copy of Manfath for this Mac and install it to
# /Applications. Ad-hoc signed — fine for local use, not for distribution
# (use Scripts/release.sh for that).
set -euo pipefail

cd "$(dirname "$0")/.."

command -v xcodegen >/dev/null || { echo "xcodegen missing: brew install xcodegen"; exit 1; }

echo "→ Generating Xcode project"
xcodegen generate --quiet

echo "→ Building Release"
xcodebuild \
  -project Manfath.xcodeproj \
  -scheme Manfath \
  -configuration Release \
  -derivedDataPath build/DerivedData \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="-" \
  DEVELOPMENT_TEAM="" \
  -quiet \
  build

APP="build/DerivedData/Build/Products/Release/Manfath.app"
[ -d "$APP" ] || { echo "Build output not found: $APP"; exit 1; }

echo "→ Installing to /Applications"
osascript -e 'tell application "Manfath" to quit' >/dev/null 2>&1 || true
pkill -x Manfath >/dev/null 2>&1 || true
sleep 1
rm -rf /Applications/Manfath.app
cp -R "$APP" /Applications/
xattr -dr com.apple.quarantine /Applications/Manfath.app 2>/dev/null || true

echo "→ Launching"
open /Applications/Manfath.app
echo "Done. Open the popover with ⌘⌥P."
