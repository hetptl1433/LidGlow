#!/bin/sh
# LidGlow update installer. Run detached by LidGlow with /bin/sh after it has verified and staged
# a new copy of the app next to the running one:
#
#   lidglow-install-update.sh <app-pid> <current-app> <staged-app> <previous-dir>
#
# It waits for LidGlow to exit, moves the old bundle to <previous-dir>/previous.app, renames the
# staged bundle into place and reopens LidGlow. If any step fails, the old bundle is restored and
# reopened. Exit status: 0 installed, 1 failed and rolled back, 2 timed out waiting for LidGlow.
#
# Environment (for tests): LIDGLOW_UPDATE_NO_RELAUNCH=1 skips the final `open`;
# LIDGLOW_UPDATE_WAIT_SECONDS overrides the 60 second wait.
trap '' HUP

PID="$1"
CURRENT="$2"
STAGED="$3"
PREVIOUS_DIR="$4"

if [ -z "$PID" ] || [ -z "$CURRENT" ] || [ -z "$STAGED" ] || [ -z "$PREVIOUS_DIR" ]; then
  exit 64
fi
case "$PID" in *[!0-9]*) exit 64 ;; esac

PREVIOUS="$PREVIOUS_DIR/previous.app"
WAIT="${LIDGLOW_UPDATE_WAIT_SECONDS:-60}"
case "$WAIT" in *[!0-9]*) WAIT=60 ;; esac

relaunch() {
  [ -n "$LIDGLOW_UPDATE_NO_RELAUNCH" ] && return 0
  /usr/bin/open "$CURRENT" >/dev/null 2>&1
  return 0
}

# Wait for the running app to exit (five checks a second).
ticks=0
limit=$((WAIT * 5))
while kill -0 "$PID" 2>/dev/null; do
  if [ "$ticks" -ge "$limit" ]; then
    rm -rf "$STAGED"
    exit 2
  fi
  ticks=$((ticks + 1))
  sleep 0.2
done

rollback() {
  # Put the old bundle back exactly where it was, whatever state the swap reached.
  if [ ! -d "$CURRENT" ] && [ -d "$PREVIOUS" ]; then
    mv "$PREVIOUS" "$CURRENT" 2>/dev/null
  fi
  rm -rf "$STAGED"
  relaunch
  exit 1
}

[ -d "$CURRENT" ] || rollback
[ -d "$STAGED" ] || rollback
mkdir -p "$PREVIOUS_DIR" || rollback
chmod 700 "$PREVIOUS_DIR" 2>/dev/null
rm -rf "$PREVIOUS"

if ! mv "$CURRENT" "$PREVIOUS"; then
  # A failed cross-volume move can leave a partial copy behind; the original stays in place.
  [ -d "$CURRENT" ] && rm -rf "$PREVIOUS"
  rollback
fi
if ! mv "$STAGED" "$CURRENT"; then
  rm -rf "$CURRENT"
  rollback
fi
if [ ! -x "$CURRENT/Contents/MacOS/LidGlow" ]; then
  rm -rf "$CURRENT"
  rollback
fi

relaunch
exit 0
