#!/bin/sh
# Build, verify and atomically install Dropmunk. Set LAUNCH=1 to open it.
# INSTALL_DIR, BUILD_DIR, INSTALL_BUNDLE, SKIP_BUILD and UNIVERSAL are optional.
set -eu

cd "$(dirname "$0")/.."
APP="Dropmunk.app"
BUNDLE_ID="com.aarondfrancis.osdrop"
DEST_DIR="${INSTALL_DIR:-/Applications}"
BUILD_ROOT="${BUILD_DIR:-$PWD/build}"
BUILT="${INSTALL_BUNDLE:-$BUILD_ROOT/$APP}"
# An in-place update must use the installed path and its lock. Never
# create a second copy alongside a legacy installation.
if [ ! -e "$DEST_DIR/$APP" ] && [ ! -L "$DEST_DIR/$APP" ] && [ ! -d "$DEST_DIR/.$APP.previous" ] &&
   { [ -d "$DEST_DIR/OS Drop.app" ] || [ -d "$DEST_DIR/.OS Drop.app.previous" ]; }; then
  APP="OS Drop.app"
fi
dest="$DEST_DIR/$APP"
old="$DEST_DIR/.$APP.previous"
lock="$DEST_DIR/.$APP.install.lock"

[ -w "$DEST_DIR" ] || { echo "error: $DEST_DIR isn't writable by $(id -un)" >&2; exit 1; }
if [ "${SKIP_BUILD:-0}" != 1 ]; then
  BUILD_DIR="$BUILD_ROOT" UNIVERSAL="${UNIVERSAL:-0}" bash scripts/build-app.sh
fi

# Match UpdateInstallation.swift. File descriptor 9 stays open in this shell
# across staging and launch, and the kernel releases its lock on process exit.
exec 9<"$DEST_DIR"
swift -e '
import Foundation
import Darwin
guard flock(STDIN_FILENO, LOCK_EX | LOCK_NB) == 0 else { exit(1) }
let marker = URL(fileURLWithPath: CommandLine.arguments[1])
if FileManager.default.fileExists(atPath: marker.path) {
    guard let raw = try? String(contentsOf: marker, encoding: .utf8),
          let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
          pid > 0, kill(pid, 0) != 0, errno == ESRCH else { exit(1) }
    try FileManager.default.removeItem(at: marker)
}
try Data((CommandLine.arguments[2] + "\n").utf8).write(to: marker, options: .withoutOverwriting)
' "$lock" "$$" <&9 || { echo "error: couldn't acquire install lock at $lock" >&2; exit 1; }

stage_dir=""
keep_backup=0
cleanup() {
  if [ -n "$stage_dir" ] && [ "$keep_backup" = 0 ]; then
    rm -rf "$stage_dir"
  fi
  rm -f "$lock"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Recover installations interrupted by older versions of the installer.
if [ ! -e "$dest" ] && [ -d "$old" ]; then mv "$old" "$dest"; fi
[ -d "$BUILT" ] || { echo "error: $BUILT wasn't built" >&2; exit 1; }
codesign --verify --deep --strict "$BUILT"
stage_dir=$(mktemp -d "$DEST_DIR/.$APP.installing.XXXXXXXX")
staged="$stage_dir/$APP"
ditto "$BUILT" "$staged"
codesign --verify --deep --strict "$staged"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$staged/Contents/Info.plist")
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$staged/Contents/Info.plist")
[ "$bundle_id" = "$BUNDLE_ID" ] || { echo "error: unexpected bundle identity" >&2; exit 1; }

running() {
  osascript -e "application id \"$BUNDLE_ID\" is running" 2>/dev/null | grep -q true
}

exchange_apps() {
  swift -e '
import Darwin
let args = CommandLine.arguments
guard renamex_np(args[1], args[2], UInt32(RENAME_SWAP)) == 0 else {
    perror("Could not exchange app bundles")
    exit(1)
}
' "$staged" "$dest"
}

if running; then
  echo "Quitting Dropmunk…"
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" || true
  i=0
  while running; do
    i=$((i + 1))
    [ "$i" -le 20 ] || { echo "error: Dropmunk didn't quit" >&2; exit 1; }
    sleep 0.5
  done
fi

if [ -d "$dest" ] && [ ! -L "$dest" ]; then
  keep_backup=1
  if ! exchange_apps; then
    keep_backup=0
    exit 1
  fi
elif [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
  mv "$staged" "$dest"
else
  echo "error: refusing to replace unexpected item at $dest" >&2
  exit 1
fi

launch_app() {
  open "$dest" || return 1
  i=0
  until running; do
    i=$((i + 1))
    [ "$i" -le 40 ] || return 1
    sleep 0.25
  done
}

if [ "${LAUNCH:-0}" = 1 ] && ! launch_app; then
  echo "error: Dropmunk failed to launch" >&2
  if [ "$keep_backup" = 1 ]; then
    if exchange_apps; then
      keep_backup=0
      echo "Restored the previous app." >&2
    else
      echo "Recover the previous app from $staged" >&2
    fi
  fi
  exit 1
fi
keep_backup=0
echo "Installed Dropmunk $version at $dest"
