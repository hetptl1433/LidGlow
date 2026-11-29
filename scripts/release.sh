#!/bin/zsh
set -euo pipefail

# Notarized DMG on this Mac: build, Developer ID sign, package, sign the DMG,
# notarize with Apple, staple, then verify with Gatekeeper.
#
# One-time setup (DISTRIBUTION.md, "Notarized DMG on your own Mac"):
#   1. A "Developer ID Application" certificate with its private key in your keychain.
#   2. Notary credentials saved in your keychain:
#        xcrun notarytool store-credentials lidglow-notary --apple-id <email> --team-id <TEAM_ID>
#
# Usage: zsh scripts/release.sh [output-dir]          (default: dist/)
# Env:   LIDGLOW_SIGN_IDENTITY   certificate name or SHA-1, when you have several Developer ID identities
#        LIDGLOW_NOTARY_PROFILE  notarytool keychain profile name (default: lidglow-notary)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/dist}"
mkdir -p "$OUT" && OUT="$(cd "$OUT" && pwd)"  # build.sh changes directory; keep paths absolute.
PROFILE="${LIDGLOW_NOTARY_PROFILE:-lidglow-notary}"

fail() { print -u2 -- "error: $*"; exit 1; }
step() { print -- "\n==> $*"; }

# Submits one file, waits at most 30 minutes, and prints Apple's log unless it is accepted.
notarize() {
  local file="$1" label="$2" result submission notary_status
  result="$(xcrun notarytool submit "$file" --keychain-profile "$PROFILE" --wait --timeout 30m \
    --output-format json)" || true
  submission="$(plutil -extract id raw -o - - <<< "$result" 2>/dev/null || true)"
  notary_status="$(plutil -extract status raw -o - - <<< "$result" 2>/dev/null || true)"
  print -- "$label submission ${submission:-?}: ${notary_status:-no result}"
  if [[ "$notary_status" != "Accepted" ]]; then
    [[ -n "$submission" ]] && xcrun notarytool log "$submission" --keychain-profile "$PROFILE" \
      || print -u2 -- "$result"
    fail "Apple did not accept the $label; the log above lists each problem."
  fi
}

# Check credentials before spending time on a build.
identity="${LIDGLOW_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
  ids="$(security find-identity -v -p codesigning \
    | awk -F'"' '/"Developer ID Application:/ { split($1, f, " "); print f[2] }' | sort -u)"
  [[ -n "$ids" ]] || fail "No \"Developer ID Application\" certificate with a private key is in your keychain.
       Create one in Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application."
  (( $(print -r -- "$ids" | wc -l) == 1 )) \
    || fail "Several Developer ID Application identities found; set LIDGLOW_SIGN_IDENTITY to one of them."
  identity="$ids"
fi
print -- "Signing identity: $(security find-identity -v -p codesigning | grep -F "$identity" | head -1 | cut -d'"' -f2)"

xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1 \
  || fail "Notary profile \"$PROFILE\" is missing or its credentials were rejected.
       Run: xcrun notarytool store-credentials $PROFILE --apple-id <email> --team-id <TEAM_ID>"

step "Building LidGlow.app"
rm -rf "$OUT/LidGlow.app"
"$ROOT/scripts/build.sh" "$OUT"
APP="$OUT/LidGlow.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="$OUT/LidGlow-$VERSION-macOS-$(uname -m).dmg"

step "Signing with Developer ID and hardened runtime"
zsh "$ROOT/scripts/sign-release.sh" "$APP" "$identity"

# Stapling the app too means a copy dragged out of the DMG opens without an online check.
step "Notarizing the app (usually a few minutes)"
NOTARY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/lidglow-notary.XXXXXX")"
trap 'rm -rf "$NOTARY_DIR"' EXIT
ditto -c -k --keepParent "$APP" "$NOTARY_DIR/LidGlow.zip"
notarize "$NOTARY_DIR/LidGlow.zip" "app"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"

step "Packaging $DMG"
zsh "$ROOT/scripts/package-dmg.sh" "$APP" "$DMG"
codesign --force --sign "$identity" --timestamp "$DMG"
codesign --verify --strict "$DMG"

step "Notarizing the DMG"
notarize "$DMG" "DMG"

step "Stapling the DMG ticket and verifying"
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
hdiutil verify -quiet "$DMG"

print -- "\nNotarized DMG ready: $DMG"
shasum -a 256 "$DMG"
