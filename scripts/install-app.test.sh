#!/bin/sh
# Use disposable bundles, real filesystem exchanges and mocked app interaction.
set -eu
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
app="Dropmunk.app"
unset INSTALL_BUNDLE UNIVERSAL LAUNCH
export INSTALL_DIR="$root/apps with spaces" SKIP_BUILD=1 BUILD_DIR="$root/build products"
built="$BUILD_DIR/$app"
mkdir -p "$root/scripts" "$root/bin" "$INSTALL_DIR/.$app.previous" "$built/Contents"
cp "$(dirname "$0")/install-app.sh" "$(dirname "$0")/quit-app.sh" "$root/scripts/"
mkdir -p "$root/build/$app/Contents"
touch "$INSTALL_DIR/.$app.previous/original" "$built/replacement" "$root/build/$app/stale"
plist="$built/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :CFBundleShortVersionString string 0.1.0' "$plist" >/dev/null
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string com.aarondfrancis.osdrop' "$plist"
cp "$plist" "$root/build/$app/Contents/"
export PATH="$root/bin:$PATH"
cat > "$root/bin/osascript" <<'MOCK'
#!/bin/sh
case "$*" in
  *"to quit"*)
    printf '%s\n' "$*" >> "$INSTALL_DIR/quit"
    case "${QUIT_RESULT:-quit}" in
      quit) rm -f "$INSTALL_DIR/running" ;;
      cancel) echo "User canceled. (-128)" >&2; exit 1 ;;
      ignore) ;;
    esac
    ;;
  *) [ -f "$INSTALL_DIR/running" ] && echo true ;;
esac
MOCK
cat > "$root/bin/open" <<'MOCK'
#!/bin/sh
[ "$1" = "$INSTALL_DIR/Dropmunk.app" ] || exit 1
touch "$INSTALL_DIR/attempted"
[ "${ALLOW_LAUNCH:-0}" = 1 ] || exit 1
touch "$INSTALL_DIR/running"
MOCK
cat > "$root/bin/codesign" <<'MOCK'
#!/bin/sh
exit "${SIGN_STATUS:-0}"
MOCK
cat > "$root/bin/swift" <<'MOCK'
#!/bin/sh
case "$2" in
  *RENAME_SWAP*)
    [ "${FAIL_PUBLISH:-0}" = 0 ] || exit 1
    if [ "${FAIL_RESTORE:-0}" = 1 ] && [ -f "$INSTALL_DIR/attempted" ]; then exit 1; fi
    ;;
esac
exec /usr/bin/swift "$@"
MOCK
chmod +x "$root/bin/"*
installer="$root/scripts/install-app.sh"
lock="$INSTALL_DIR/.$app.install.lock"

# A retry recovers the sole remaining copy even when verification fails.
if SIGN_STATUS=1 sh "$installer"; then exit 1; fi
test -f "$INSTALL_DIR/$app/original"

if FAIL_PUBLISH=1 sh "$installer"; then exit 1; fi
test -f "$INSTALL_DIR/$app/original"
if LAUNCH=1 sh "$installer" 2>"$root/error"; then exit 1; fi
grep -q "Restored the previous app" "$root/error"
test -f "$INSTALL_DIR/$app/original"
test ! -e "$lock"

# A live legacy installer or an in-app update blocks installation.
shlock -p "$$" -f "$lock"
if sh "$installer" 2>"$root/error"; then exit 1; fi
grep -q "acquire install lock" "$root/error"
test -f "$INSTALL_DIR/$app/original"
rm "$lock"
(
  exec 8<"$INSTALL_DIR"
  /usr/bin/swift -e 'import Darwin; exit(flock(0, LOCK_EX | LOCK_NB))' <&8
  if sh "$installer" 2>"$root/error"; then exit 1; fi
  grep -q "acquire install lock" "$root/error"
  test -f "$INSTALL_DIR/$app/original"
)

# A running app is asked to quit. Cancelling or ignoring the request changes nothing.
touch "$INSTALL_DIR/running"
if QUIT_RESULT=cancel sh "$installer" 2>"$root/error"; then exit 1; fi
grep -q "still running" "$root/error"
if QUIT_RESULT=ignore QUIT_TIMEOUT=1 sh "$installer" 2>"$root/error"; then exit 1; fi
grep -q "didn't quit" "$root/error"
test -f "$INSTALL_DIR/running"
test -f "$INSTALL_DIR/$app/original"
test ! -e "$lock"
test -z "$(find "$INSTALL_DIR" -name '*.installing.*' -print)"
grep -q "with timeout of 1 seconds" "$INSTALL_DIR/quit"

# Successful swap reclaims a stale marker and cleans up staging.
printf '999999\n' > "$lock"
sh "$installer"
test ! -e "$INSTALL_DIR/running"
test -f "$INSTALL_DIR/$app/replacement"
test ! -e "$INSTALL_DIR/.$app.previous"
test ! -e "$lock"
test -z "$(find "$INSTALL_DIR" -name '*.installing.*' -print)"

if INSTALL_BUNDLE="$root/missing/$app" sh "$installer" 2>"$root/error"; then exit 1; fi
grep -q "wasn't built" "$root/error"
test -f "$INSTALL_DIR/$app/replacement"
mkdir "$root/first install"
INSTALL_DIR="$root/first install" BUILD_DIR="build products" LAUNCH=1 ALLOW_LAUNCH=1 sh "$installer"
test -f "$root/first install/running"
test -f "$root/first install/$app/replacement"
test ! -e "$root/first install/$app/stale"
# Use the existing path for a legacy install and keep the old updater lock.
legacy="$root/legacy"
mkdir -p "$legacy/OS Drop.app"
shlock -p "$$" -f "$legacy/.OS Drop.app.install.lock"
if INSTALL_DIR="$legacy" sh "$installer" 2>"$root/error"; then exit 1; fi
grep -q "acquire install lock" "$root/error"
rm "$legacy/.OS Drop.app.install.lock"
INSTALL_DIR="$legacy" sh "$installer"
test -f "$legacy/OS Drop.app/replacement"
test ! -e "$legacy/$app"

# If rollback itself fails, keep the previous copy and report where to recover it.
mkdir -p "$root/recovery/$app"
touch "$root/recovery/$app/original"
if INSTALL_DIR="$root/recovery" FAIL_RESTORE=1 LAUNCH=1 sh "$installer" 2>"$root/error"; then exit 1; fi
saved="$(sed -n 's/^Recover the previous app from //p' "$root/error")"
test -n "$saved"
test -f "$saved/original"
test -f "$root/recovery/$app/replacement"
test ! -e "$root/recovery/.$app.install.lock"
echo "install-app.test.sh passed"
