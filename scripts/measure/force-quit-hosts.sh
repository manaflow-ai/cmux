#!/usr/bin/env bash
# Force quit with agents at work, base against head (scripts/measure/force_quit_hosts.py does the driving): the
# quit-gamut A/B (quit-gamut.sh head=) with the `forcequit` path (forceTerminate, as the Dock's Force Quit), the
# app launched as its own responsible process, and a CuaDriver recording of each round from the quit until the
# in-flight turn finished after the reopen. Per round: which processes macOS attributed to the app before the
# quit, whether the agent survived, and whether its turn finished.
#   cmux-ci run --class exclusive --measurement --label measure --display \
#     --script scripts/measure/force-quit-hosts.sh --ref <sha> --arg=head=SHA --arg=base=SHA \
#     [--arg=rounds=2] [--arg=states=midturn,tool] [--arg=paths=forcequit,forcequit-dock] [--arg=build_timeout=4800] \
#     --artifact .build/force-quit-hosts/report.tgz --timeout 14400
# build_timeout= is each side's build budget in seconds (quit-gamut.sh's; this wrapper's default 4800: a cold base
# build outgrew 2400s in fleet job a02b23984bdaf046e4f8b9a8, and a fleet step cannot set GAMUT_BUILD_TIMEOUT_S).
# Prints FQH-ROUND lines and quit-gamut's QG-AB medians; keeps gamut.json, app.log and the videos in report.tgz.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
args=() states="midturn,tool" paths="forcequit,forcequit-dock" build_timeout=4800
for arg in "$@"; do
  case "$arg" in
    states=*) states="${arg#states=}" ;;
    paths=*) paths="${arg#paths=}" ;;
    build_timeout=*) build_timeout="${arg#build_timeout=}" ;;
    head=*|base=*|rounds=*) args+=("$arg") ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
printf '%s\n' ${args[@]+"${args[@]}"} | grep -q '^head=' || { echo "head= is required" >&2; exit 2; }
# quit-gamut.sh's A/B, its check swapped for this one and its output kept apart.
runner="scripts/measure/.force-quit-hosts-gamut.sh"
sed -e 's#scripts/ci/quit_gamut_check.py#scripts/measure/force_quit_hosts.py#g' \
    -e 's#\.build/quit-gamut#.build/force-quit-hosts#g' scripts/measure/quit-gamut.sh >"$runner" || exit 3
grep -q 'scripts/measure/force_quit_hosts.py --dmg "$out/$side.dmg"' "$runner" \
  || { echo "quit-gamut.sh changed: its check call was not found" >&2; exit 3; }
bash "$runner" ${args[@]+"${args[@]}"} "build_timeout=$build_timeout" "paths=$paths" "states=$states" "video=$states"
