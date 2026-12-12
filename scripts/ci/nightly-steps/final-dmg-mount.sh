#!/usr/bin/env bash
# The final DMG, attached once per job and read by every check after it (nightly.yml nightly-next-one and
# verify-final-dmg-nightly).
#
#   final-dmg-mount.sh attach DMG   attach DMG read-only at $RUNNER_TEMP/final-dmg-mnt (hdiutil's checksum
#                                   check of the image runs here, once), and print the two KEY=VALUE lines
#                                   that name it (CMUX_FINAL_DMG_MOUNT, CMUX_FINAL_DMG_IMAGE): the caller
#                                   exports them and appends them to $GITHUB_ENV.
#   final-dmg-mount.sh app DMG      print the .app inside the shared mount when that mount is DMG's (the same
#                                   file, attached at that mountpoint now); exit 1 otherwise, and the caller
#                                   attaches DMG itself as before.
#   final-dmg-mount.sh detach       take the shared mount down (never fails a step).
#
# Why: the verify step, the launch smoke, the acpmux soak and the bundle size budget each attached the same
# 300 MB image again, and hdiutil checked its checksums every time. Two of those attached it at once (the
# size budget runs beside the smoke), and hdiutil refused the second: "attach failed - Resource busy"
# (run 47706480801), which turned the size budget red with no size read. One attach, before any of them
# starts, leaves nothing to collide with.
set -uo pipefail

mnt="${RUNNER_TEMP:?}/final-dmg-mnt"
HDIUTIL="${CMUX_HDIUTIL_TOOL:-hdiutil}"

abs() { python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"; }

# The image path hdiutil has attached at the mountpoint, or nothing.
attached_image() {
  "$HDIUTIL" info -plist 2>/dev/null | python3 -I -c '
import os, plistlib, sys
mount = os.path.realpath(sys.argv[1])
try:
    info = plistlib.loads(sys.stdin.buffer.read())
except Exception:
    sys.exit(0)
for image in info.get("images") or []:
    points = [e.get("mount-point") for e in image.get("system-entities") or []]
    if any(p and os.path.realpath(p) == mount for p in points):
        print(os.path.realpath(image.get("image-path") or ""))
        break' "$1"
}

case "${1:-}" in
  attach)
    dmg="${2:?usage: final-dmg-mount.sh attach DMG}"
    [ -f "$dmg" ] || { echo "final-dmg-mount: no DMG at $dmg" >&2; exit 1; }
    image="$(abs "$dmg")"
    if [ "$(attached_image "$mnt")" != "$image" ]; then
      "$0" detach
      mkdir -p "$mnt"
      "$HDIUTIL" attach "$image" -nobrowse -readonly -noautoopen -mountpoint "$mnt" >/dev/null \
        || { echo "final-dmg-mount: cannot attach $image" >&2; exit 1; }
    fi
    printf 'CMUX_FINAL_DMG_MOUNT=%s\nCMUX_FINAL_DMG_IMAGE=%s\n' "$mnt" "$image"
    ;;
  app)
    dmg="${2:?usage: final-dmg-mount.sh app DMG}"
    [ -n "${CMUX_FINAL_DMG_MOUNT:-}" ] && [ -n "${CMUX_FINAL_DMG_IMAGE:-}" ] && [ -f "$dmg" ] || exit 1
    [ "$(abs "$dmg")" = "$CMUX_FINAL_DMG_IMAGE" ] || exit 1
    [ "$(attached_image "$CMUX_FINAL_DMG_MOUNT")" = "$CMUX_FINAL_DMG_IMAGE" ] || exit 1
    app="$(find "$CMUX_FINAL_DMG_MOUNT" -maxdepth 1 -name '*.app' -type d -print -quit)"
    [ -n "$app" ] || exit 1
    printf '%s\n' "$app"
    ;;
  detach)
    [ -n "$(attached_image "$mnt")" ] || { rmdir "$mnt" 2>/dev/null; exit 0; }
    # LaunchServices registered the mounted app when it was attached; forget it before the volume goes.
    lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    if [ -x "$lsregister" ]; then
      for app in "$mnt"/*.app; do [ -d "$app" ] && "$lsregister" -u "$app" >/dev/null 2>&1; done
    fi
    # A reader that just exited can hold the volume a moment ("Resource busy"): a few plain tries, then -force.
    for _ in 1 2 3 4 5; do
      "$HDIUTIL" detach "$mnt" >/dev/null 2>&1 && break
      sleep 2
    done
    [ -z "$(attached_image "$mnt")" ] || "$HDIUTIL" detach -force "$mnt" >/dev/null 2>&1 \
      || echo "::warning title=final DMG mount::could not detach $mnt"
    rmdir "$mnt" 2>/dev/null
    exit 0
    ;;
  *)
    echo "usage: final-dmg-mount.sh attach DMG | app DMG | detach" >&2
    exit 2
    ;;
esac
