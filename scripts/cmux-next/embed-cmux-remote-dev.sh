#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Embeds the pinned, team-signed "cmux Remote (dev).app"
# (cmux-remote-dev.pin.json; docs/cmux-remote.md) at
#   Contents/Library/cmux Remote (dev).app
# of a DEV build, where its cmux-tui daemon finds it, copies it outside the app
# and starts it; its Computer Use worker hosts libcmux_computer_use.dylib from
# its Frameworks. Run from the cmux-next target's "Embed cmux Remote (dev)"
# phase. The bytes are never re-signed (cmux Remote's code
# identity, and so its macOS grants, must stay the same across builds).
# A Release build embeds it only with CMUX_NEXT_EMBED_CMUX_REMOTE_IN_RELEASE=1 (decision of
# 2026-11-16: the third-party notices and the load-command check of a published build do not cover
# the embedded bundle yet). Without the variable a Release build prints one note line and embeds
# nothing, and with CMUX_NEXT_REQUIRE_CMUX_REMOTE=1 and not the variable it fails: a build that
# requires the asset does not go out with none. With the variable, Release requires the asset.
# CMUX_NEXT_ALLOW_NO_CMUX_REMOTE=1 is the opt-in of such a Release build that may go out with no cmux
# Remote (decision of 2026-11-16): on a Mac with no source for the asset (no cached zip, a store
# that gives no URL for it, no read credentials) that build prints one NOT EMBEDDED warning line and
# embeds nothing (docs/cmux-remote.md). With the opt-in a missing pin file, a failed download and a
# sha256 mismatch still fail the build, and CMUX_NEXT_REQUIRE_CMUX_REMOTE=1 is stronger than it.
# DEV and bench builds also skip embedding cmux Remote (dev) by default so they run Computer Use
# in the bundled Screen Sharing helper ("cmux DEV Helper.app"), matching NIGHTLY and Release
# ("cmux NIGHTLY Helper.app"). Set CMUX_NEXT_SKIP_CMUX_REMOTE=0 (or CMUX_NEXT_REQUIRE_CMUX_REMOTE=1)
# to opt back in to embedding cmux Remote (dev) in a DEV or bench build; with opt-in, DEV warns and
# embeds nothing unless CMUX_NEXT_REQUIRE_CMUX_REMOTE=1, and a sha256 mismatch fails.
# CMUX_NEXT_SKIP_CMUX_REMOTE=1 embeds nothing.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="${TARGET_BUILD_DIR:?}/${WRAPPER_NAME:?}"
name="cmux Remote (dev).app"
dest="$app/Contents/Library/$name"
stamp="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/embed-cmux-remote-dev.stamp"
skip() {
  echo "note: not embedding cmux Remote (dev): $1"
  rm -rf "$dest"
  rm -f "$stamp"
  exit 0
}
[[ "${CMUX_NEXT_SKIP_CMUX_REMOTE:-0}" == "1" ]] && skip "CMUX_NEXT_SKIP_CMUX_REMOTE=1"
[[ " ${ARCHS:-arm64} " == *" arm64 "* ]] || skip "ARCHS=${ARCHS:-} has no arm64"
pin="${CMUX_NEXT_CMUX_REMOTE_PIN:-$SCRIPT_DIR/cmux-remote-dev.pin.json}"
required="${CMUX_NEXT_REQUIRE_CMUX_REMOTE:-0}"
bench=0
[[ " ${OTHER_SWIFT_FLAGS:-} " == *" -DCMUX_BENCH_HOOKS "* ]] && bench=1
allow_no_source=0
if [[ "${CONFIGURATION:-}" == "Release" && "$bench" == "0" ]]; then
  if [[ "${CMUX_NEXT_EMBED_CMUX_REMOTE_IN_RELEASE:-0}" != "1" ]]; then
    [[ "$required" == "1" ]] && { echo "error: CMUX_NEXT_REQUIRE_CMUX_REMOTE=1 in a Release build needs CMUX_NEXT_EMBED_CMUX_REMOTE_IN_RELEASE=1 (a Release build embeds cmux Remote only when asked)" >&2; exit 1; }
    skip "Release configuration (embedded only with CMUX_NEXT_EMBED_CMUX_REMOTE_IN_RELEASE=1)"
  fi
  [[ "$required" != "1" && "${CMUX_NEXT_ALLOW_NO_CMUX_REMOTE:-0}" == "1" ]] && allow_no_source=1
  required=1
else
  if [[ "${CMUX_NEXT_SKIP_CMUX_REMOTE-}" != "0" && "$required" != "1" ]]; then
    skip "DEV/bench configuration (uses Screen Sharing helper by default; set CMUX_NEXT_SKIP_CMUX_REMOTE=0 to embed cmux Remote (dev))"
  fi
fi
if [[ ! -f "$pin" ]]; then
  [[ "$required" == "1" ]] && { echo "error: cmux Remote requires pin file $pin" >&2; exit 1; }
  skip "no pin file $pin"
fi
args=(--optional)
[[ "$required" == "1" ]] && args=()
[[ "$allow_no_source" == "1" ]] && args=(--allow-no-source)
fetch=0
zip="$("$SCRIPT_DIR/ensure-signed-pinned-asset.sh" "$pin" ${args[@]+"${args[@]}"})" || fetch=$?
if [[ "$fetch" == "3" && "$allow_no_source" == "1" ]]; then
  echo "warning: cmux-remote-dev: NOT EMBEDDED (this Mac has no cached zip and no read credentials)" >&2
  rm -rf "$dest"
  rm -f "$stamp"
  exit 0
fi
[[ "$fetch" == "0" ]] || exit "$fetch"
[[ -n "$zip" ]] || skip "the pinned cmux Remote is unavailable"
if command -v sha256sum >/dev/null 2>&1; then
  read -r want _ < <(sha256sum "$zip")
else
  want="$(python3 -I -c '
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(1048576), b""):
        h.update(chunk)
print(h.hexdigest())
' "$zip")"
fi
if [[ -f "$stamp" && "$(<"$stamp")" == "$want" ]] && codesign --verify --strict "$dest" 2>/dev/null; then
  echo "note: cmux Remote (dev) already embedded ($want)"
  exit 0
fi
rm -rf "$dest"
mkdir -p "$app/Contents/Library"
ditto -x -k "$zip" "$app/Contents/Library"
[[ -d "$dest" ]] || { echo "error: $zip has no $name" >&2; exit 1; }
codesign --verify --strict --deep "$dest" || { echo "error: the embedded cmux Remote's signature does not verify" >&2; exit 1; }
_verify_rc=0
python3 -I - "$dest" <<'PY' || _verify_rc=$?
import os, plistlib, sys

dest = sys.argv[1]
try:
    with open(os.path.join(dest, "Contents", "Info.plist"), "rb") as f:
        bid = plistlib.load(f).get("CFBundleIdentifier")
except Exception:
    bid = None
if bid != "com.cmuxterm.remote.dev":
    sys.stderr.write("error: the embedded cmux Remote is not com.cmuxterm.remote.dev\n")
    sys.exit(1)

# Nothing in it may be a .framework: a fleet cross build re-signs nested frameworks ad hoc.
stack = [dest]
while stack:
    cur = stack.pop()
    try:
        with os.scandir(cur) as it:
            for entry in it:
                if entry.is_dir(follow_symlinks=False):
                    if entry.name.endswith(".framework"):
                        sys.stderr.write("error: cmux Remote must ship no nested .framework (build-cmux-remote-dev.sh)\n")
                        sys.exit(2)
                    stack.append(entry.path)
    except OSError:
        continue

if not os.path.isfile(os.path.join(dest, "Contents", "Frameworks", "libcmux_computer_use.dylib")):
    sys.stderr.write(
        "error: the pinned cmux Remote has no libcmux_computer_use.dylib "
        "(built before the Computer Use engine; rebuild it with build-cmux-remote-dev.sh)\n"
    )
    sys.exit(2)
PY
if [[ "$_verify_rc" -eq 2 ]]; then
  rm -rf "$dest"
  exit 1
elif [[ "$_verify_rc" -ne 0 ]]; then
  exit 1
fi
python3 -I "$SCRIPT_DIR/../ci/macho_minos.py" scan "$dest" --floor "${MACOSX_DEPLOYMENT_TARGET:-14.0}" ||
  { rm -rf "$dest"; echo "error: the pinned cmux Remote cannot load on macOS ${MACOSX_DEPLOYMENT_TARGET:-14.0}" >&2; exit 1; }
stamp_dir="${stamp%/*}"
[[ "$stamp_dir" != "$stamp" && -n "$stamp_dir" ]] && mkdir -p "$stamp_dir"

echo "$want" > "$stamp"
echo "note: embedded cmux Remote (dev) sha256 $want"
