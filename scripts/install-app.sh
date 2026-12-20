#!/bin/sh
# Builds OS Drop and installs it atomically as /Applications/OS Drop.app.
#
#   sh scripts/install-app.sh
#
# Env overrides:
#   INSTALL_DIR     Destination directory (default: /Applications)
#   SKIP_BUILD=1    Install an already-built .app bundle without rebuilding
#   INSTALL_BUNDLE  Explicit path to an OS Drop.app bundle
#   UNIVERSAL=1     Build universal arm64 + x86_64 binary
#   LAUNCH=1        Launch /Applications/OS Drop.app after installing (default: 0)
#
# The new copy is staged beside the destination, verified with codesign, then
# swapped in with two renames so a failed build or copy leaves the installed
# app untouched. OAuth tokens and settings live in Keychain and UserDefaults
# so they survive reinstalls.
set -eu

cd "$(dirname "$0")/.."
APP="OS Drop.app"
BUNDLE_ID="com.aarondfrancis.osdrop"
DEST_DIR="${INSTALL_DIR:-/Applications}"

if [ ! -w "$DEST_DIR" ]; then
  echo "error: $DEST_DIR isn't writable by $(id -un)" >&2
  exit 1
fi

dest="$DEST_DIR/$APP"
staged="$DEST_DIR/.$APP.installing"
old="$DEST_DIR/.$APP.previous"
lock="$DEST_DIR/.$APP.install.lock"
shlock -p "$$" -f "$lock" || { echo "error: couldn't acquire install lock at $lock" >&2; exit 1; }
trap 'rm -f "$lock"' EXIT

# Recover if a previous install stopped between the two renames.
if [ ! -e "$dest" ] && [ -d "$old" ]; then
  mv "$old" "$dest"
fi

BUILD_ROOT="${BUILD_DIR:-$PWD/build}"
BUILT="${INSTALL_BUNDLE:-$BUILD_ROOT/$APP}"

if [ "${SKIP_BUILD:-0}" != 1 ]; then
  if [ "${UNIVERSAL:-0}" = 1 ]; then
    BUILD_DIR="$BUILD_ROOT" bash scripts/build-app.sh --universal
  else
    BUILD_DIR="$BUILD_ROOT" bash scripts/build-app.sh
  fi
fi

[ -d "$BUILT" ] || { echo "error: $BUILT wasn't built" >&2; exit 1; }
codesign --verify --deep --strict "$BUILT"

# Quit a running copy cleanly so the swap doesn't pull files out from under it.
if osascript -e "application id \"$BUNDLE_ID\" is running" 2>/dev/null | grep -q true; then
  echo "Quitting OS Drop…"
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" || true
  i=0
  while osascript -e "application id \"$BUNDLE_ID\" is running" 2>/dev/null | grep -q true; do
    i=$((i + 1))
    [ $i -gt 20 ] && { echo "error: OS Drop didn't quit" >&2; exit 1; }
    sleep 0.5
  done
fi

rm -rf "$staged"
ditto "$BUILT" "$staged"
codesign --verify --deep --strict "$staged"
if [ -d "$dest" ]; then
  rm -rf "$old"
  mv "$dest" "$old"
fi
if ! mv "$staged" "$dest"; then
  if [ -d "$old" ]; then mv "$old" "$dest"; fi
  exit 1
fi
rm -rf "$old"

version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$dest/Contents/Info.plist")
echo "Installed OS Drop $version at $dest"

if [ "${LAUNCH:-0}" = 1 ]; then
  open "$dest"
fi
