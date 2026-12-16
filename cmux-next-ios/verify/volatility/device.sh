#!/usr/bin/env bash
# The Workspaces volatility bench on a connected iPhone (verify/volatility/README.md, "Gate").
#
# Usage: device.sh --tag TAG [--device UDID] [--out DIR] [--live-structure 0|1] [--env NAME=VALUE]... CASE...
#   CASE: PROFILE-ROWS, PROFILE one of steady, heavy, burst (e.g. burst-545, heavy-5000).
#
# The phone must have the tag's Demo build (bundle dev.cmux.mobile.TAG), installed by
# `cmux-next-ios/scripts/review.sh --tag TAG`. Each case launches the app with the rig's
# environment (CMUX_MOBILE_LIST_VOLATILITY, ..._COUNT, ..._EXIT_WHEN_DONE, mock auth) over
# `devicectl device process launch`, waits for the rig to exit, and copies its result
# (Library/Caches/volatility.json) to DIR/CASE.json. There is no UI test on a phone, so the finger
# phases are skipped; every other phase runs as on the simulator. Then gate.py judges DIR.
# Nothing here builds anything or steals focus on the Mac; the phone's screen shows the app.
set -euo pipefail

tag=""
device=""
out="artifacts/volatility-device"
live=""
extra=()
cases=()
while [ $# -gt 0 ]; do
  case "$1" in
    --tag) tag="$2"; shift 2 ;;
    --device) device="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --live-structure) live="$2"; shift 2 ;;
    --env) extra+=("DEVICECTL_CHILD_$2"); shift 2 ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) cases+=("$1"); shift ;;
  esac
done
[ -n "$tag" ] || { echo "device.sh: --tag TAG is required" >&2; exit 2; }
[ "${#cases[@]}" -gt 0 ] || cases=(steady-545 burst-545 heavy-5000)
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
bundle="dev.cmux.mobile.$tag"
here="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$out"

if [ -z "$device" ]; then
  list="$(mktemp)"
  xcrun devicectl list devices --json-output "$list" >/dev/null
  device="$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1]))["result"]["devices"]; print(next((x["hardwareProperties"]["udid"] for x in d if x.get("hardwareProperties",{}).get("platform")=="iOS" and x.get("connectionProperties",{}).get("tunnelState")!="unavailable"), ""))' "$list")"
  rm -f "$list"
  [ -n "$device" ] || { echo "device.sh: no connected iPhone (devicectl list devices)" >&2; exit 2; }
fi
echo "device.sh: $bundle on $device, cases: ${cases[*]}"

for name in "${cases[@]}"; do
  profile="${name%-*}"
  rows="${name##*-}"
  case "$profile" in steady|heavy|burst) ;; *) echo "device.sh: unknown profile in $name" >&2; exit 2 ;; esac
  json="$(mktemp)"
  env_args=(
    DEVICECTL_CHILD_CMUX_MOBILE_MOCK_AUTH=1
    DEVICECTL_CHILD_CMUX_MOBILE_LIST_VOLATILITY="$profile"
    DEVICECTL_CHILD_CMUX_MOBILE_LIST_COUNT="$rows"
    DEVICECTL_CHILD_CMUX_MOBILE_VOLATILITY_CASE="$name-device"
    DEVICECTL_CHILD_CMUX_MOBILE_LIST_EXIT_WHEN_DONE=1
  )
  [ -n "$live" ] && env_args+=(DEVICECTL_CHILD_CMUX_MOBILE_LIST_LIVE_STRUCTURE="$live")
  [ "${#extra[@]}" -gt 0 ] && env_args+=("${extra[@]}")
  echo "device.sh: $name"
  # --console waits for the app to exit (the rig exits once it wrote its result). The `--` keeps
  # devicectl from reading the app's own arguments (`-cmux-mobile-tab`) as its options.
  env "${env_args[@]}" xcrun devicectl device process launch --terminate-existing --console --device "$device" \
    "$bundle" -- -cmuxMobile.setupComplete YES -cmux-mobile-tab workspaces -cmux-mobile-no-restore > "$out/$name.console.txt" 2>&1 || true
  rm -f "$json"
  xcrun devicectl device copy from --device "$device" --domain-type appDataContainer --domain-identifier "$bundle" \
    --source Library/Caches/volatility.json --destination "$out/$name.json" >/dev/null
  # The gate reads `VOLATILITY <case> <json>` lines.
  printf 'VOLATILITY %s-device %s\n' "$name" "$(tr -d '\n' < "$out/$name.json")" > "$out/$name.result.log"
done
python3 -I "$here/gate.py" "$out" --json "$out/volatility-gate.json"
