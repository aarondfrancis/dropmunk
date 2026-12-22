#!/usr/bin/env bash
# Finder persists window layout on volumes in /Volumes. Other mounts stay private.
# Callers must run detach_dmg in their EXIT trap before removing the image.
DMG_MOUNT_ROOT=""
DMG_MOUNT_POINT=""
DMG_DEVICE=""
DMG_ATTACHMENT_UNKNOWN=0

attach_dmg() {
  local image="$1" mode="$2" result=0
  local -a options
  case "$mode" in
    layout) options=(-readwrite -noverify) ;;
    write) options=(-readwrite -noverify -nobrowse) ;;
    read) options=(-readonly -nobrowse) ;;
    *) echo "Invalid disk image mode: $mode" >&2; return 2 ;;
  esac
  DMG_MOUNT_ROOT="$(mktemp -d)"
  if [[ "$mode" != layout ]]; then
    DMG_MOUNT_POINT="$DMG_MOUNT_ROOT/Dropmunk"
    mkdir "$DMG_MOUNT_POINT"
    options+=(-mountpoint "$DMG_MOUNT_POINT")
  fi
  DMG_ATTACHMENT_UNKNOWN=1
  hdiutil attach "$image" "${options[@]}" -noautoopen -plist > "$DMG_MOUNT_ROOT/attach.plist" || result=$?
  if ! read_dmg_attachment "$image"; then
    echo "error: cannot identify the attachment for $image. Inspect $DMG_MOUNT_ROOT/attach.plist." >&2
    return 72
  fi
  DMG_ATTACHMENT_UNKNOWN=0
  if [[ "$result" != 0 || -z "$DMG_DEVICE" || -z "$DMG_MOUNT_POINT" || ! -d "$DMG_MOUNT_POINT/Dropmunk.app" ]]; then
    echo "error: could not mount Dropmunk image at $DMG_MOUNT_POINT" >&2
    return 1
  fi
}

# When attach fails between mounting and reporting its result, look up the
# exact working image. Never select a disk by its volume name alone.
read_dmg_attachment() {
  local info
  info="$(node - "$DMG_MOUNT_ROOT/attach.plist" "$1" "$DMG_MOUNT_POINT" <<'NODE'
const { execFileSync } = require("node:child_process");
const { realpathSync } = require("node:fs");
// A user may already have the same image open. Private mounts must match
// both the image and the directory reserved by this invocation.
const wanted = process.argv[4] && realpathSync(process.argv[4]);
const matchesMount = entries => !wanted || entries.some(entry => {
  try { return entry["mount-point"] && realpathSync(entry["mount-point"]) === wanted; }
  catch { return false; }
});
const plist = (key, source, input) => JSON.parse(
  execFileSync("plutil", ["-extract", key, "json", "-o", "-", source], { input })
);
let entries;
try {
  entries = plist("system-entities", process.argv[2]);
} catch {
  const image = realpathSync(process.argv[3]);
  const images = plist("images", "-", execFileSync("hdiutil", ["info", "-plist"]));
  entries = images.find(item => {
    try { return realpathSync(item["image-path"]) === image && matchesMount(item["system-entities"]); }
    catch { return false; }
  })?.["system-entities"] ?? [];
}
if (entries.some(entry => entry["mount-point"]) && !matchesMount(entries)) {
  throw new Error("Unexpected disk image mount point");
}
const devices = entries.map(entry => entry["dev-entry"]).filter(Boolean);
const device = devices.find(value => /^\/dev\/disk\d+$/.test(value)) || devices[0] || "";
const mount = entries.find(entry => entry["mount-point"])?.["mount-point"] || "";
process.stdout.write(device + "\t" + mount);
NODE
)" || return 1
  DMG_DEVICE="${info%%$'\t'*}"
  if [[ -z "$DMG_MOUNT_POINT" ]]; then DMG_MOUNT_POINT="${info#*$'\t'}"; fi
}

detach_dmg() {
  [[ -n "$DMG_MOUNT_ROOT" ]] || return 0
  [[ "$DMG_ATTACHMENT_UNKNOWN" == 0 ]] || return 1
  local target="${DMG_DEVICE:-$DMG_MOUNT_POINT}"
  if [[ -n "$DMG_DEVICE" ]] || [[ -d "$DMG_MOUNT_POINT" &&
      "$(stat -f %d "$DMG_MOUNT_POINT")" != "$(stat -f %d "$DMG_MOUNT_ROOT")" ]]; then
    if ! hdiutil detach "$target" -quiet 2>/dev/null; then
      sleep 1
      if ! hdiutil detach "$target" -force -quiet; then
        echo "error: could not detach $target at $DMG_MOUNT_POINT. Preserving disk image." >&2
        return 1
      fi
    fi
  fi
  # Never recursively delete a mount point.
  if [[ -d "$DMG_MOUNT_ROOT/Dropmunk" ]]; then rmdir "$DMG_MOUNT_ROOT/Dropmunk" || return 1; fi
  rm -f "$DMG_MOUNT_ROOT/attach.plist"
  rmdir "$DMG_MOUNT_ROOT" || return 1
  DMG_MOUNT_ROOT=""
  DMG_MOUNT_POINT=""
  DMG_DEVICE=""
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  trap 'detach_dmg || exit 72' EXIT
  attach_dmg "$1" "$2"
  shift 2
  "$@" "$DMG_MOUNT_POINT"
fi
