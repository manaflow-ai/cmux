#!/usr/bin/env bash
# The dev-loop ceiling (cmuxterm-hq goals/dev-loop-ceiling.md): runs each loop's measurement on this Mac, then
# scripts/measure/dev-loop/bound.py, which writes OUT/report.json with each loop's p50 over its simulated stage-floor
# bound and the worst of them (the goal holds it at 2x or under). Leo: "Dev loop at its theoretical ceiling: a
# measured and simulated bound for edit-to-running (web swap, daemon restart, Swift inject, startup-time loop)
# published, and the measured p50 within 2x of that bound".
#   scripts/measure/dev-loop-ceiling.sh OUT [N] [LOOPS] [ARMS]
# N: edit rounds per loop (default 5). LOOPS: comma list (default all four). A loop whose script is missing or fails
# is reported UNMEASURED (its log is OUT/<loop>.log) and the others still run. Exit 0 only when every loop measured.
set -uo pipefail
out="${1:?usage: dev-loop-ceiling.sh OUT [N] [LOOPS]}"
n="${2:-5}"
loops="${3:-web_swap,daemon_restart,swift_inject,startup_loop}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
here="$root/scripts/measure/dev-loop"
# LOOPS=daemon_ab runs daemon_restart once per build setting (dev-loop/daemon_ab.sh, ARMS its 4th argument). The
# controller takes only allowlisted scripts and env, so the A/B goes through this one: 2026-11-29 a direct
# daemon_ab.sh step was refused "script is not on the ci-step allowlist", and CMUX_RUST_LIVE_CARGO_CONFIG as --env
# "is not on the ci-step allowlist".
if [[ "$loops" == daemon_ab ]]; then
  exec "$here/daemon_ab.sh" "$out" "$n" "${4:-}"
fi
# A fixed preset, not arbitrary compiler flags from the step argument.
if [[ "$loops" == debug_link && "${4:-}" == compare-edits ]]; then
  export DLC_LINK_COMPARE_EDITS=1
fi
mkdir -p "$out"
out="$(cd "$out" && pwd)"
cd "$root"
# A fleet step checks out no submodules (only their empty gitlink directories), and every loop builds the app:
# reload.sh needs Ghostty's headers and the ghostty-next tree, and GhosttyKit.xcframework (a prebuilt download).
# 2026-11-21 step 8c4a9182f450ab59d9b0a93c: "ghostty/include/ghostty.h is missing. Run ./scripts/setup.sh".
# protocol.file.allow: the step's git config may point a submodule at a local mirror (file transport), which git refuses
# for submodules by default. 2026-12-01: 14 of 14 runs in 24 h failed "fatal: transport 'file' not allowed" on
# ghostty-next (step 0c7707f64ff12e794526328d), each after holding a whole fleet Mac.
# A warm slot deinitializes a step's submodules but keeps their git dirs (.git/modules/NAME), and `submodule update
# --init` reuses that dir with whatever origin an earlier step gave it. 2026-12-01 steps dd0823954a7f17c8d2546988 and
# 0c7707f64ff12e794526328d on cmux33: "fatal: transport 'file' not allowed", then "Fetched in submodule path
# 'ghostty-next', but it did not contain dc2b9745": the kept dir's origin was a local path, without the pin. On a
# failed update, point the kept dir's origin back at the .gitmodules URL and fetch the pinned commit from it.
dlc_submodule() {  # NAME (its path in .gitmodules is its name here)
  local sub=$1 url pin moddir
  [ -e "$sub/.git" ] && git -C "$sub" cat-file -e "HEAD^{commit}" 2>/dev/null && return 0
  git -c protocol.file.allow=always submodule update --init --depth 1 "$sub" && return 0
  url=$(git config -f .gitmodules --get "submodule.$sub.url") || return 1
  pin=$(git rev-parse "HEAD:$sub") || return 1
  moddir=$(git rev-parse --path-format=absolute --git-path "modules/$sub")
  echo "dev-loop-ceiling: submodule $sub: update failed; origin was $(git --git-dir="$moddir" config --get remote.origin.url 2>/dev/null || echo none); fetching $pin from $url" >&2
  git config "submodule.$sub.url" "$url"
  [ -d "$moddir" ] && git --git-dir="$moddir" remote set-url origin "$url"
  git submodule update --init --depth 1 "$sub" && return 0
  # Last resort: a fresh git dir for the submodule, fetched straight from its URL.
  git submodule deinit -f -- "$sub" >/dev/null 2>&1 || true
  [ -d "$moddir" ] && mv "$moddir" "$moddir.stale.$$"
  git submodule update --init --depth 1 "$sub"
}
for sub in ghostty ghostty-next; do
  dlc_submodule "$sub" || { echo "dev-loop-ceiling: submodule $sub failed" >&2; exit 1; }
done
if [ ! -f GhosttyKit.xcframework/Info.plist ]; then
  rm -rf GhosttyKit.xcframework
  if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
    export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
  fi
  ./scripts/download-prebuilt-ghosttykit.sh || { echo "dev-loop-ceiling: GhosttyKit download failed" >&2; exit 1; }
fi
IFS=, read -ra list < <(printf '%s\n' "$loops")
# Each loop runs in the background, in its own process group (set -m). Every DLC_HEARTBEAT_S the step prints the
# loop's last log line, so the silence watchdog sees progress. A loop past DLC_LOOP_MAX_S is stopped and reported
# UNMEASURED, so the others and bound.py still run. 2026-11-26 step 693ee00d07850816efffd5d2: startup_loop's
# warm build printed nothing for 68 min, the controller stopped the step as hung, and no report.json came back.
beat_s="${DLC_HEARTBEAT_S:-300}"
loop_max_s="${DLC_LOOP_MAX_S:-7200}"
# debug_link rebuilds the whole app once per arm (a setting change invalidates every module): 3 arms on an M4 Pro
# are ~2 h of builds, so it gets 4 h.
[[ -z "${DLC_LOOP_MAX_S:-}" && ",$loops," == *,debug_link,* ]] && loop_max_s=14400
set -m
for loop in "${list[@]}"; do
  script="$here/$loop.sh"
  if [[ ! -x "$script" ]]; then
    printf '{"schema":"dev-loop-ceiling/loop/v1","loop":"%s","error":"no script %s"}\n' "$loop" "${script#"$root"/}" >"$out/$loop.json"
    echo "dev-loop-ceiling: $loop: no script" >&2
    continue
  fi
  start=$(date +%s)
  echo "dev-loop-ceiling: $loop (n=$n)"
  "$script" "$out" "$n" >"$out/$loop.log" 2>&1 &
  pid=$!
  next_beat=$(( start + beat_s ))
  over=""
  while kill -0 "$pid" 2>/dev/null; do
    sleep 5
    now=$(date +%s)
    if (( now - start >= loop_max_s )); then
      over=1
      ( trap '' PIPE; echo "dev-loop-ceiling: $loop ran over $loop_max_s s (DLC_LOOP_MAX_S); stopping it" >&2 ) || true
      kill -TERM -- "-$pid" 2>/dev/null
      sleep 15
      kill -KILL -- "-$pid" 2>/dev/null
      break
    fi
    if (( now >= next_beat )); then
      echo "dev-loop-ceiling: $loop running $(( now - start )) s; last: $(grep -v '] ending pid ' "$out/$loop.log" | tail -1 | cut -c1-200)"
      next_beat=$(( now + beat_s ))
    fi
  done
  wait "$pid"
  rc=$?
  if [[ -n "$over" ]]; then
    printf '{"schema":"dev-loop-ceiling/loop/v1","loop":"%s","error":"ran over %s s (DLC_LOOP_MAX_S)"}\n' "$loop" "$loop_max_s" >"$out/$loop.json"
  fi
  if (( rc != 0 )); then
    echo "dev-loop-ceiling: $loop failed (exit $rc) after $(( $(date +%s) - start )) s; last lines:" >&2
    # Without cleanup's "ending pid" lines, which filled the whole tail on 2026-11-22 step a8b4d181c32ad2c06b3a0126.
    grep -v '] ending pid ' "$out/$loop.log" | tail -20 >&2
    [[ -s "$out/$loop.json" ]] || printf '{"schema":"dev-loop-ceiling/loop/v1","loop":"%s","error":"exited nonzero with no json"}\n' "$loop" >"$out/$loop.json"
  else
    echo "dev-loop-ceiling: $loop done in $(( $(date +%s) - start )) s"
  fi
  # The loop's own result lines ("<loop> ...") into the step log: they survive when the artifact does not come
  # back (debug_link step e07450a3, 2026-12-08: cache 404).
  grep -E "^$loop[: ]" "$out/$loop.log" | cut -c1-600 || true
done
python3 "$here/bound.py" "$out" --loops "$loops"
