#!/usr/bin/env bash
# A side copy of one published NIGHTLY with a commit's code swapped in (side-instance.sh make --swap), started once
# on a fleet Mac with no account: does the copy run the swapped files, does its first start select production,
# does Sign In open the macOS popup, does Cancel leave it signed out, and does it leave the account's consent
# folder alone (by path only; nothing in a consent folder is read).
#   cmux-ci run --class light --os macos --display --label cua-driver-granted \
#     --script scripts/measure/side-copy-first-start.sh --ref <sha> --arg=dmg=URL --arg=dmg-sha=HEX \
#     --input tab-switch-app=sha256:HEX --artifact .build/side-copy-first-start/report.tgz --timeout 1500
# The input is a zip of the swap folder (app/Contents/..., own-frameworks.txt).
# Prints SCF lines. Exit 0 all as expected, 1 a product failure, 3 the rig could not run it.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/side-copy-first-start"
rm -rf "$out" && mkdir -p "$out"
dmg="" sha=""
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    dmg-sha=*) sha="${arg#dmg-sha=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
swapzip="${CMUX_CI_TAB_SWITCH_APP:-}"
[[ -n "$dmg" && "$sha" =~ ^[0-9a-f]{64}$ && -f "$swapzip" ]] || { echo "SCF FAIL rig: dmg=, dmg-sha= and the swap zip are required"; exit 3; }
echo "SCF host macOS $(sw_vers -productVersion)"
work="$(mktemp -d "${TMPDIR:-/tmp}/side-copy.XXXXXX")"
mkdir -p "$work/side" "$work/app" "$work/swap"
CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh" name="openmac" mnt=""
# shellcheck disable=SC2317  # run by the EXIT trap
cleanup() {
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "$mnt" ]] && hdiutil detach "$mnt" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/n.dmg" "$dmg" || { echo "SCF FAIL rig: download"; exit 3; }
echo "$sha  $work/n.dmg" | shasum -a 256 -c - >/dev/null || { echo "SCF FAIL rig: the dmg is not the pinned one"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/n.dmg" >/dev/null || exit 3
from="$work/app/cmux NIGHTLY.app"
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$from" || exit 3
hdiutil detach "$mnt" >/dev/null && mnt=""
ditto -x -k "$swapzip" "$work/swap" || exit 3
swap="$work/swap"
[[ -d "$swap/app" && -f "$swap/own-frameworks.txt" ]] || { echo "SCF FAIL rig: the zip is no swap folder"; exit 3; }
real="$(python3 -I -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')"
here() { local h; for h in "$HOME" "$real"; do [[ -e "$h/$1" ]] && { echo present; return; }; done; echo absent; }
before="$(here .acpmux/machine-consent)"

"$side" make "$name" --from "$from" --swap "$swap" >&2 || { echo "SCF FAIL make"; exit 1; }
app="$("$side" path "$name")"
python3 -I scripts/measure/side-copy-check.py "$app" "$swap" "$from" | tee "$out/files.txt"
[[ ${PIPESTATUS[0]} == 0 ]] || { echo "SCF FAIL files: the copy does not run the swapped build"; exit 1; }
codesign --verify --deep --strict "$app" && echo "SCF seal ok"
python3 -I - "$CMUX_SIDE_ROOT/$name/config/debug-tunables.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["values"].update({"auth.signInWindow": "popup", "agent.updatePeers": False})
json.dump(d, open(p, "w"), indent=2); print("SCF tunables", json.dumps(d["values"], sort_keys=True))
PY
CMUX_NEXT_ACCESSIBILITY=1 "$side" launch "$name" --shown >&2 || { echo "SCF FAIL launch"; exit 1; }
key="$(eval "$("$side" cli-env "$name")"; echo "$CMUX_BUNDLE_ID${CMUX_TAG:+--$CMUX_TAG}")"
python3 scripts/measure/side-copy-first-start.py --socket "$("$side" socket "$name")" --out "$out"
status=$?
"$side" cli "$name" -- cloud env get --json 2>&1 | head -c 600; echo
after="$(here .acpmux/machine-consent)" home="$(here ".acpmux/builds/$key")" own="$(here ".acpmux/builds/$key/machine-consent")"
echo "SCF consent account_folder=$before->$after copy_home=$home copy_folder=$own (made at the first join) key=$key"
[[ "$before" == "$after" && "$home" == present ]] || { echo "SCF FAIL consent folder"; status=1; }
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "SCF exit=$status"
exit "$status"
