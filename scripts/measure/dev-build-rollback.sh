#!/usr/bin/env bash
# What it measures: how fast a DEV build goes back to an earlier build and forks with its data, on one Mac, through
# scripts/cmux-next/side-instance.sh (what every warm DEV slot runs: loop.py remake_side). Leo, 2026-12-10: "you can
# roll back and clone and whatever the thing really quickly. we want it to feel as ergonomic as an electron app".
#
#   scripts/measure/dev-build-rollback.sh NAME [--from APP] [--rounds N] [--out FILE]
#
# NAME is a side instance (a warm slot's warm-a / warm-b, with CMUX_SIDE_ROOT set to its root); with --from APP it is
# made from APP first. Each round, wall clock, the copy running before and after (its own CLI answers):
#   remake      stop, make NAME again from the same app, launch: what changing a slot's build costs once the build
#               is done (the rebuild before it is minutes: loop push p50; not run here). It also gives NAME a history
#               entry to roll back to
#   rollback    `side-instance.sh rollback NAME`: the build before back in place and running
#   rollforward the same again: back to the build the rollback replaced
#   clone_cold  `side-instance.sh clone NAME NAME-fork`: no warm spare, so the copy and its seal run now
#   clone       `side-instance.sh clone NAME` with NAME's warm spare ready (`spare NAME`, made in the background after
#               each make/rollback/clone of a slot's copy): the clone NAME-f1 with NAME's data, not launched
#   clone_launch the same, launched: running with its own socket
#   spare_bg    the background spare's own make (what keeps the next clone warm; not on anyone's wait)
# One JSON object a round on stdout (and appended to --out). Nothing is built.
# Run (a fleet Mac, a Release app installed): cmux-ci run --label measure --display --script
#   scripts/measure/dev-build-rollback.sh --ref <sha> --arg=dbr --arg=--from --arg="/Applications/cmux NEXT.app"
#   --arg=--out --arg=.build/dev-build-rollback.jsonl --artifact .build/dev-build-rollback.jsonl
set -euo pipefail
# Spares only where this script asks for them (`spare`), so no background make overlaps a timed step.
export CMUX_SIDE_SPARE=0
if [[ $OSTYPE == darwin* ]] && ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 501)); then BASH_COMPAT=50; fi

side="${SIDE_INSTANCE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../cmux-next" && pwd)/side-instance.sh}"
name="${1:?usage: dev-build-rollback.sh NAME [--from APP] [--rounds N] [--out FILE]}"; shift
from="" rounds=1 out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --from) from="$2"; shift 2 ;;
    --rounds) rounds="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    *) echo "dev-build-rollback: unknown argument $1" >&2; exit 2 ;;
  esac
done
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
since() { python3 -c 'import sys; print(round(float(sys.argv[2]) - float(sys.argv[1]), 2))' "$1" "$(now)"; }
quiet() { "$@" >/dev/null 2>"${TMPDIR:-/tmp}/dbr-step.err" || { cat "${TMPDIR:-/tmp}/dbr-step.err" >&2; return 1; }; }
commit_of() {
  local plist; plist="$("$side" path "$1")/Contents/Info.plist"
  [[ -f "$plist" ]] || { echo unknown; return 0; }
  /usr/libexec/PlistBuddy -c "Print :CMUXCommit" "$plist" 2>/dev/null || echo unknown
}

if [[ -n "$from" ]]; then
  quiet "$side" stop "$name" --force || true
  quiet "$side" make "$name" --from "$from" --spare
  eval "$("$side" cli-env "$name")" || exit 3  # the copy's own CLI scope, before it launches
  quiet "$side" launch "$name" --parked -- --skip-onboarding
fi
marker_from="$(sed -n 's/^from=//p' "${CMUX_SIDE_ROOT:-$HOME/Library/Application Support/cmux-side}/$name/.side-instance")"
[[ -d "$marker_from" ]] || { echo "dev-build-rollback: $name's app ($marker_from) is gone; pass --from APP" >&2; exit 1; }
live=(); if grep -qx 'live=1' "${CMUX_SIDE_ROOT:-$HOME/Library/Application Support/cmux-side}/$name/.side-instance"; then live=(--live-code); fi
label="$(basename "$("$side" path "$name")" .app)"
fork="$name-fork"

for ((r = 1; r <= rounds; r++)); do
  t="$(now)"; quiet "$side" stop "$name" --force
  quiet "$side" make "$name" --from "$marker_from" --label "$label" --spare ${live[@]+"${live[@]}"}
  quiet "$side" launch "$name" --parked -- --skip-onboarding; remake="$(since "$t")"
  t="$(now)"; quiet "$side" rollback "$name"; rollback="$(since "$t")"; back_to="$(commit_of "$name")"
  t="$(now)"; quiet "$side" rollback "$name"; rollforward="$(since "$t")"
  quiet "$side" remove "$fork" --force 2>/dev/null || true
  t="$(now)"; quiet "$side" clone "$name" "$fork"; clone_cold="$(since "$t")"
  quiet "$side" remove "$fork" --force
  t="$(now)"; quiet "$side" spare "$name"; spare_bg="$(since "$t")"
  t="$(now)"; made="$("$side" clone "$name")"; clone="$(since "$t")"
  printf '%s\n' "$made" | grep -q 'from the warm spare' || echo "dev-build-rollback: the clone did not take the spare" >&2
  quiet "$side" remove "$(printf '%s\n' "$made" | sed -n 's/^clone=//p')" --force
  quiet "$side" spare "$name"
  t="$(now)"; made="$("$side" clone "$name" --launch --parked)"; clone_launch="$(since "$t")"
  copy="$(printf '%s\n' "$made" | sed -n 's/^clone=//p')"
  own_socket=false; [[ "$("$side" socket "$name")" != "$("$side" socket "$copy")" ]] && own_socket=true
  quiet "$side" remove "$copy" --force
  line="$(printf '{"round": %d, "name": "%s", "commit": "%s", "rolled_back_to": "%s", "remake_s": %s, "rollback_s": %s, "rollforward_s": %s, "clone_cold_s": %s, "clone_s": %s, "clone_launch_s": %s, "spare_bg_s": %s, "clone_own_socket": %s}' \
    "$r" "$name" "$(commit_of "$name")" "$back_to" "$remake" "$rollback" "$rollforward" "$clone_cold" "$clone" "$clone_launch" "$spare_bg" "$own_socket")"
  echo "$line"
  if [[ -n "$out" ]]; then mkdir -p "$(dirname "$out")"; echo "$line" >>"$out"; fi
done
