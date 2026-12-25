#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Signs the unsigned "cmux Remote (dev).app" (build-cmux-remote-dev.sh) with an
# Apple Development identity from this Mac's keychain (hardened runtime;
# libcmux_computer_use.dylib, libcmux_rd_screen.dylib and libWebRTC.dylib get the same team signature, so library
# validation holds), verifies it against the designated requirement the
# cmux-tui daemon checks (identifier com.cmuxterm.remote.dev, cmux's team), and
# writes the signed zip and its pin cmux-remote-dev.pin.json. Every DEV build
# embeds these exact bytes, so cmux Remote's code identity, and the person's
# Accessibility and Screen Recording grants, stay the same until the pin
# changes. Codesign only; nothing is built here; the key never leaves this Mac.
#
#   sign-cmux-remote-dev.sh UNSIGNED.zip [--identity NAME] [--keychain PATH] [--timestamp] [--out DIR]
#
# --identity NAME picks the certificate (default: the keychain's first Apple
# Development one), --keychain PATH reads it from that keychain, --timestamp
# asks Apple's time stamp server: CI
# signs with the Developer ID certificate from a temporary keychain and Apple's
# time stamp; the pin's "signing" field records the certificate kind.
#
# Then publish the zip where builds read it: `cmux-ci artifact-put` (the
# controller store; ensure-signed-pinned-asset.sh reads it by sha256) and, with
# the R2 write credentials, publish-signed-pinned-asset.sh.
set -euo pipefail
zip="${1:?usage: sign-cmux-remote-dev.sh UNSIGNED.zip [--identity NAME] [--keychain PATH] [--timestamp] [--out DIR]}"; shift
identity=""; keychain=(); timestamp=--timestamp=none; out="$PWD"
while (( $# )); do
  case "$1" in
    --identity) identity="${2:?}"; shift 2 ;;
    --keychain) keychain=(--keychain "${2:?}"); shift 2 ;;
    --timestamp) timestamp=--timestamp; shift ;;
    --out) out="${2:?}"; shift 2 ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
done
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "$identity" ]]; then
  identity="$(security find-identity -v -p codesigning ${keychain[1]+"${keychain[1]}"} | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)"
fi
[[ -n "$identity" ]] || { echo "error: no Apple Development identity in the keychain (pass --identity)" >&2; exit 1; }
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
ditto -x -k "$zip" "$work"
app="$work/cmux Remote (dev).app"
[[ -d "$app" ]] || { echo "error: $zip has no cmux Remote (dev).app" >&2; exit 1; }
IFS=$'\t' read -r app_bundle_id tree < <(
  /usr/bin/python3 -I - "$app/Contents/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    d = plistlib.load(f)
print(f"{d.get('CFBundleIdentifier', '')}\t{d.get('CmuxRemoteSourceTree', '')}")
PY
)
[[ "$app_bundle_id" == com.cmuxterm.remote.dev ]] ||
  { echo "error: unexpected bundle id" >&2; exit 1; }
# codesign-retry.sh: with --timestamp, Apple's timestamp service fails for a moment now and then.
sign() { "$SCRIPT_DIR/../codesign-retry.sh" --force --options runtime "$timestamp" ${keychain[@]+"${keychain[@]}"} --sign "$identity" "$@"; }
sign "$app/Contents/Frameworks/libcmux_computer_use.dylib"
sign "$app/Contents/Frameworks/libWebRTC.dylib"
sign "$app/Contents/Frameworks/libcmux_rd_screen.dylib"
sign "$app"
cs_info="$(codesign -dvv "$app" 2>&1)"
team="$(printf '%s\n' "$cs_info" | sed -n 's/^TeamIdentifier=//p')"
codesign --verify --strict --deep -R="identifier \"com.cmuxterm.remote.dev\" and anchor apple generic and certificate leaf[subject.OU] = \"$team\"" "$app"
[[ "$team" == 7WLXT3NR37 ]] || { echo "error: signed by team $team, not cmux's" >&2; exit 1; }
signing="$(printf '%s\n' "$cs_info" | sed -nE 's/^Authority=(Developer ID Application|Apple Development):.*/\1/p' | head -1)"
[[ -n "$signing" ]] || { echo "error: the leaf certificate is neither Developer ID Application nor Apple Development" >&2; exit 1; }
mkdir -p "$out"
signed="$out/cmux-remote-dev-macos-arm64.zip"
rm -f "$signed"
ditto -c -k --keepParent --sequesterRsrc "$app" "$signed"
sha="$(/usr/bin/python3 -I - "$SCRIPT_DIR/cmux-remote-dev.pin.json" "$signed" "$zip" "$tree" "$team" "$signing" <<'PY'
import hashlib, json, sys

def sha_file(p: str) -> str:
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

path, signed_zip, unsigned_zip, tree, team, signing = sys.argv[1:7]
sha = sha_file(signed_zip)
unsigned = sha_file(unsigned_zip)
with open(path, "w", encoding="utf-8") as handle:
    json.dump({
        "asset": "cmux-remote-dev-macos-arm64.zip",
        "arch": "arm64",
        "sha256": sha,
        "r2_bucket": "cmux-cef",
        "r2_key": f"cua-helper-dev/{sha}/cmux-remote-dev-macos-arm64.zip",
        "bundle_id": "com.cmuxterm.remote.dev",
        "remote_source_tree": tree,
        "signing": signing,
        "team_id": team,
        "unsigned_sha256": unsigned,
    }, handle, indent=2)
    handle.write("\n")
print(sha)
PY
)"
echo "$signed"
echo "sha256 $sha"
