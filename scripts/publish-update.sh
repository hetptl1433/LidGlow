#!/bin/zsh
# Copies a signed LidGlow DMG and its manifest into the Folio website repo and prints the git
# commands to publish them. It never runs git itself.
#
#   zsh scripts/publish-update.sh <dmg> <folio-repo-path>
#
# Expects lidglow.json (from scripts/sign-update.swift) next to the DMG.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: publish-update.sh <dmg> <folio-repo-path>" >&2
  exit 64
fi
DMG="$1"
FOLIO="$2"
MANIFEST="$(dirname "$DMG")/lidglow.json"

[[ -f "$DMG" ]] || { echo "DMG not found: $DMG" >&2; exit 1; }
[[ -f "$MANIFEST" ]] || { echo "Manifest not found: $MANIFEST (run scripts/sign-update.swift first)" >&2; exit 1; }
[[ -d "$FOLIO/public" ]] || { echo "Not a Folio checkout (no public/ folder): $FOLIO" >&2; exit 1; }
/usr/bin/python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$MANIFEST" \
  || { echo "The manifest is not valid JSON" >&2; exit 1; }

# The manifest must describe this exact DMG.
EXPECTED_LENGTH="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["length"])' "$MANIFEST")"
EXPECTED_SHA="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["sha256"])' "$MANIFEST")"
[[ "$(stat -f %z "$DMG")" == "$EXPECTED_LENGTH" ]] || { echo "The DMG size does not match the manifest. Sign it again." >&2; exit 1; }
[[ "$(shasum -a 256 "$DMG" | cut -d' ' -f1)" == "$EXPECTED_SHA" ]] || { echo "The DMG checksum does not match the manifest. Sign it again." >&2; exit 1; }

mkdir -p "$FOLIO/public/downloads" "$FOLIO/public/updates"
cp "$DMG" "$FOLIO/public/downloads/$(basename "$DMG")"
cp "$MANIFEST" "$FOLIO/public/updates/lidglow.json"
echo "Copied $(basename "$DMG") to $FOLIO/public/downloads/"
echo "Copied the manifest to $FOLIO/public/updates/lidglow.json"
echo
echo "Review, then publish yourself:"
echo "  cd \"$FOLIO\""
echo "  git add public/downloads/$(basename "$DMG") public/updates/lidglow.json"
echo "  git commit -m \"Publish $(basename "$DMG")\""
echo "  git push"
echo
echo "After the deploy, check: curl -s https://folio-pearl-delta.vercel.app/updates/lidglow.json"
