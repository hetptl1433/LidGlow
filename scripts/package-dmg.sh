#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/dist/LidGlow.app}"

if [[ ! -d "$APP/Contents/MacOS" || ! -f "$APP/Contents/Info.plist" ]]; then
  echo "LidGlow.app not found at: $APP" >&2
  echo "Build it first: ./scripts/build.sh \"$ROOT/dist\"" >&2
  exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
ARCH="$(uname -m)"
OUTPUT="${2:-$ROOT/dist/LidGlow-$VERSION-macOS-$ARCH.dmg}"
mkdir -p "$(dirname "$OUTPUT")"

# A drag-to-Applications image, preserving the entire signed app bundle.
codesign --verify --deep --strict "$APP"
STAGING="$(mktemp -d "${TMPDIR:-/tmp}/lidglow-dmg.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
ditto "$APP" "$STAGING/LidGlow.app"
ln -s /Applications "$STAGING/Applications"

# Without a Developer ID signature and notarization, Gatekeeper blocks the first open of a
# downloaded copy. Ship the exact steps inside the image instead of leaving people stuck.
# Capture first: with pipefail, `codesign | grep -q` reports failure when grep exits early.
signature="$(codesign -dv --verbose=2 "$APP" 2>&1)"
if ! grep -q '^Authority=Developer ID Application:' <<< "$signature"; then
  cat > "$STAGING/Read Me First.txt" <<NOTE
LidGlow $VERSION

1. Drag LidGlow into the Applications folder.
2. Open LidGlow from Applications. This build is not notarized by Apple, so the first time
   macOS says it cannot verify LidGlow. Click Done, then open System Settings > Privacy &
   Security, scroll down, and click "Open Anyway" next to LidGlow. You only do this once.
3. LidGlow lives in the menu bar (the lightbulb icon). Closing its window keeps it running;
   choose Quit LidGlow there to hand the logo back to macOS.

The real light needs a MacBook Pro with an illuminated Apple logo (PROLED XDR display) on
macOS 15 or later. On other Macs, every effect still plays in the on-screen preview.
Source and details: https://github.com/hetptl1433/LidGlow
NOTE
fi

hdiutil create -volname "LidGlow" -srcfolder "$STAGING" -format UDZO -ov "$OUTPUT"
hdiutil verify "$OUTPUT"
shasum -a 256 "$OUTPUT"
echo "Created $OUTPUT"
