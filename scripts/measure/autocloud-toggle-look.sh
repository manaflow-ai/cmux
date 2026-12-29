#!/usr/bin/env bash
# A chat's own AutoCloud switch (the place chip in its composer, cmux#63536) driven by pointer on a published
# cmux NEXT NIGHTLY, on a fleet Mac with a console session. The NIGHTLY DMG is copied into a side instance (its
# own bundle id, data, daemon and config folder; the Mac's own apps are untouched), signed in with the step's
# own agent session (cloud-mvp-nightly-readback.py prepare), with Settings > Machines' AutoCloud enrollment and the
# placement gate on, and experiments.cloudToggle off in the copy's own settings: the AutoCloud-only path. The
# scripts/measure/autocloud-toggle-look.py driver then starts
# two throwaway chats, flips the first one's chip to Auto and back, moves it by CLI and reads the chip, relaunches
# the copy and reads it again, and checks the second chat and the copy's log and windows for errors.
#   cmux-ci run --class exclusive --display --pin-strict --sign-in agent \
#     --script scripts/measure/autocloud-toggle-look.sh --ref <sha> \
#     [--arg=build=VERSION | --arg=dmg=URL] \
#     --artifact .build/autocloud-toggle-look/report.tgz --timeout 2400
# Leo, 2026-11-27 (ask-06a0d163f1): "remember we need to be able to toggle a chat on and off of autocloud".
# Prints ATL PASS|FAIL|SKIP lines, then AUTOCLOUD_TOGGLE_LOOK {json}; report.tgz holds result.json, the CLI
# answers and the window shots. Exit 0 when every check passed, 1 on a product failure, 3 on a rig failure.
# The copy, its chats and its sign-in are removed at the end.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/autocloud-toggle-look"
rm -rf "$out" && mkdir -p "$out"
dmg="" build=""
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build="${arg#build=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
if [[ -n "$build" ]]; then
  [[ "$build" =~ ^[0-9]+$ ]] || { echo "build=VERSION takes a NIGHTLY build number" >&2; exit 2; }
  dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$build.dmg"
fi
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "no nightly DMG in the feed" >&2; exit 3; }
echo "ATL host $(hostname -s) macOS $(sw_vers -productVersion) dmg $dmg"
[[ -n "${CMUX_CI_SIGNIN_FILE:-}" ]] || { echo "ATL FAIL rig: no CMUX_CI_SIGNIN_FILE (send the step with --sign-in agent)"; exit 3; }

work="$(mktemp -d "${TMPDIR:-/tmp}/autocloud-toggle-look.XXXXXX")"
mkdir -p "$work/side" "$work/chat"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="actoggle"
cleanup() {
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "${mnt:-}" ]] && measure_detach_dmg "$mnt"
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "ATL" || { echo "ATL FAIL rig: download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
measure_detach_dmg "$mnt"; mnt=""
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux autocloud toggle" --neutral-shell >&2 || exit 3
app="$("$side" path "$name")"
config="$CMUX_SIDE_ROOT/$name/config"

folder="$work/chat/autocloud-toggle-demo"
mkdir -p "$folder"
printf '# autocloud toggle demo\n' >"$folder/README.md"
git -C "$folder" init -q && git -C "$folder" add -A \
  && git -C "$folder" -c user.name=readback -c user.email=readback@example.invalid commit -qm init

python3 scripts/measure/cloud-mvp-nightly-readback.py prepare --app "$app" --config "$config" --out "$out" \
  | sed 's/^CMR /ATL /'
[[ ${PIPESTATUS[0]} -eq 0 ]] || exit 3
[[ -s "$out/token-store-path" ]] || { echo "ATL FAIL rig: the copy was not signed in"; exit 3; }
# The AutoCloud-only path (cmux#63536): Settings > Machines' AutoCloud on, the Cloud toggle experiment off.
python3 -I - "$config/cmux-next.json" <<'PY' || exit 3
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data.pop("experiments.cloudToggle", None)
data.setdefault("experiments", {})["cloudToggle"] = False  # prepare writes dotted keys nested (set_dotted)
data.setdefault("cloud", {})["autoCloudEnroll"] = True
data.setdefault("cloud", {})["autoCloud"] = True
json.dump(data, open(path, "w"), indent=2)
print("ATL settings file", {"cloud.autoCloudEnroll": data["cloud"]["autoCloudEnroll"],
                            "cloud.autoCloud": data["cloud"]["autoCloud"],
                            "experiments.cloudToggle": data["experiments"]["cloudToggle"]})
PY

eval "$("$side" env "$name")"
unset ACPMUX_HOME ACPMUX_SOCKET ACPMUX_SESSION_ID
"$side" launch "$name" --front -- --skip-onboarding >&2 || exit 3
python3 scripts/measure/autocloud-toggle-look.py --app "$app" --pid-file "$CMUX_SIDE_ROOT/$name/pid" \
  --control-socket "$("$side" socket "$name")" --side "$side" --name "$name" --folder "$folder" \
  --dmg "$dmg" --out "$out" 2>&1 | tee "$out/run.log"
status=${PIPESTATUS[0]}
"$side" stop "$name" >&2 || true
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz --exclude token-store-path . 2>/dev/null || true
echo "ATL exit=$status"
exit "$status"
