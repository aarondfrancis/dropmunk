#!/bin/sh
# Ask Dropmunk to quit normally so it can finish or confirm active uploads.
# Never kill it. Fail if it is still running after QUIT_TIMEOUT seconds.
set -eu
BUNDLE_ID="com.aarondfrancis.osdrop"
timeout="${QUIT_TIMEOUT:-60}"
case "$timeout" in ''|*[!0-9]*) echo "error: QUIT_TIMEOUT must be whole seconds" >&2; exit 2 ;; esac

running() {
  osascript -e "application id \"$BUNDLE_ID\" is running" 2>/dev/null | grep -q true
}

running || exit 0
echo "Quitting Dropmunk…"
deadline=$(($(date +%s) + timeout))
# The reply waits while the app asks about uploads, and fails if the user cancels.
if ! osascript -e "with timeout of $timeout seconds" \
    -e "tell application id \"$BUNDLE_ID\" to quit" -e "end timeout" >/dev/null && running; then
  echo "error: Dropmunk is still running. Finish or cancel its uploads, then try again." >&2
  exit 1
fi
while running; do
  [ "$(date +%s)" -lt "$deadline" ] || {
    echo "error: Dropmunk didn't quit. Finish or cancel its uploads, then try again." >&2
    exit 1
  }
  sleep 0.5
done
