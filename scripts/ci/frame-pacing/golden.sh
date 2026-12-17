#!/usr/bin/env bash
# Golden interactions (motion guard, cx-codh2) on a 120 Hz virtual display.
#
# usage: golden.sh WORK_DIR
#   WORK_DIR holds the tagged app (app/*.app) and VDisplay.app (not with GOLDEN_DISPLAY=given), as for bench.sh. Run it in
#   the console user's GUI session (console-session.sh); CMUX_TAG is the app's baked tag.
#
# Brings up the virtual display, launches the app on it (no activation, automation socket,
# an empty config of its own, the mock agent pane), runs `golden.py drive` into
# out/golden/, and quits the app through its socket (quitEndSessions). Only the exact PIDs
# this script started are ever signaled. Judging is a separate step (`golden.py judge`).
set -uo pipefail

work="${1:?usage: golden.sh WORK_DIR}"
tag="${CMUX_TAG:?set CMUX_TAG to the baked tag of the app}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="$work/out/golden"
mkdir -p "$out"
app="$(ls -d "$work"/app/*.app 2>/dev/null | head -1)"
[ -n "$app" ] || { echo "no app under $work/app" >&2; exit 1; }
binary="$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
slug="$(printf '%s' "$tag" | tr '[:upper:]' '[:lower:]' | sed -E -e 's/[^a-z0-9]+/-/g' -e 's/^-+//' -e 's/-+$//')"
socket="/tmp/cmux-debug-$slug.sock"

# shellcheck source=SCRIPTDIR/../../lib/stop-cmux-tui-owners.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/stop-cmux-tui-owners.sh"

display_pid=""
app_pid=""

# Waits up to $2 seconds for PID $1 to exit.
wait_exit() {
  local pid="$1" seconds="$2"
  for _ in $(seq $((seconds * 4))); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.25
  done
  return 1
}

teardown() {
  if [ -n "$app_pid" ] && kill -0 "$app_pid" 2>/dev/null; then
    python3 "$here/app-rpc.py" "$socket" action.run '{"action":"quitEndSessions"}' >/dev/null 2>&1 || true
    wait_exit "$app_pid" 20 || { kill -TERM "$app_pid" 2>/dev/null; wait_exit "$app_pid" 10 || kill -KILL "$app_pid" 2>/dev/null; }
  fi
  cmux_stop_cmux_tui_owners "$app/Contents/Resources/bin"
  # Helpers that outlived the quit (acpmux, browser hosts, CEF helpers): only processes whose
  # executable lives inside this run's app bundle, each by its exact PID.
  local pid comm
  while read -r pid comm; do
    [[ "$comm" == "$app/"* ]] || continue
    echo "lingering after quit: $pid $comm" | tee -a "$out/lingering.txt" >&2
    kill -TERM "$pid" 2>/dev/null || true
  done < <(ps -axww -o pid= -o comm= 2>/dev/null)
  if [ -n "$display_pid" ]; then
    kill -TERM "$display_pid" 2>/dev/null || true
    wait_exit "$display_pid" 5 || kill -KILL "$display_pid" 2>/dev/null || true
  fi
}
trap teardown EXIT

# GOLDEN_DISPLAY=given: the caller already brought up the display (split-spring.sh --vdisplay, the
# cmux-ci fleet path of motion_frames_fleet.py), so no VDisplay.app is needed.
if [ "${GOLDEN_DISPLAY:-}" != given ]; then
  "$work/VDisplay.app/Contents/MacOS/VDisplay" 120 1800 >"$out/vdisplay.out" 2>"$out/vdisplay.err" &
  display_pid=$!
  for _ in $(seq 20); do
    grep -q '^ready\|^error' "$out/vdisplay.out" 2>/dev/null && break
    sleep 1
  done
  cat "$out/vdisplay.out"
  grep -q '^ready' "$out/vdisplay.out" || { echo "error: the virtual display never came up" >&2; exit 0; }
fi

printf '{}\n' > "$out/cmux-next.json"
rm -f "$socket"
# In-tree Chromium pages (on by default): browser_resize and split_resize time a page with the page sampler
# (debug.motion, CEFHostView+MotionSample), which finds a page by its child window or a layer-hosted root, and in tree
# there is neither, so those gestures would time nothing. One launch drives every scenario, so a run that drives either
# (every step, the default, or GOLDEN_ONLY naming one) is off. A run of other steps only (GOLDEN_ONLY=motion_frames:
# the composited window around Chromium panes, no page sampler) keeps the build's mode, the pages people get.
# in-tree.json records the mode asked for, the one the app reports at launch (debug.cef in_tree; null from a build
# before in-tree pages, which has only child windows; "unread" when the socket answered no result) and the one it
# reports after the drive (in_tree_after: at launch the engine may not have loaded yet, so a keep run reads
# "pending"). An off run whose app reports another mode, or none it could read, is not driven.
# plans/cmux-next/in-tree-pages.md, follow-ups.
in_tree_requested=off
golden_only="${GOLDEN_ONLY:-}"
named_step=
page_step=
for step in ${golden_only//,/ }; do  # golden.py only_steps: comma separated, empty names dropped
  named_step=1
  case "$step" in browser_resize|split_resize) page_step=1 ;; esac
done
[ -n "$named_step" ] && [ -z "$page_step" ] && in_tree_requested=keep
in_tree_env=()
[ "$in_tree_requested" = off ] && in_tree_env=(CMUX_IN_TREE_PAGES=0)
env ${in_tree_env[@]+"${in_tree_env[@]}"} CMUX_TAG="$tag" CMUX_NEXT_AGENT_PANE_MOCK=1 CMUX_NEXT_SOCKET_MODE=automation \
  CMUX_NEXT_NO_ACTIVATE=1 CMUX_DEV_BACKEND_MODE=local CMUX_NEXT_AGENT_PANE_FULL_RATE=1 \
  CMUX_NEXT_CONFIG_FILE="$out/cmux-next.json" CMUX_NEXT_TEST_WINDOW_SCREEN=last CMUX_NEXT_TEST_WINDOW_FRAME=80,80,1100,720 \
  "$binary" >"$out/app.log" 2>&1 </dev/null &
app_pid=$!
for _ in $(seq 90); do [ -S "$socket" ] && break; sleep 1; done
if [ ! -S "$socket" ]; then
  echo "error: no socket at $socket" | tee "$out/error.txt"
  exit 0
fi
python3 "$here/app-rpc.py" "$socket" debug.cef 2>/dev/null \
  | python3 -c 'import json, sys; print(json.dumps({"in_tree_requested": sys.argv[1], "in_tree": json.load(sys.stdin).get("in_tree")}))' "$in_tree_requested" \
  >"$out/in-tree.json" || printf '{"in_tree_requested": "%s", "in_tree": "unread"}\n' "$in_tree_requested" >"$out/in-tree.json"
# "off" at once with the switch off (the engine is not waited for); "pending" or "on" means the switch did not land.
# null: a build before in-tree pages (the bench is the workflow's, the app the ref's), child windows only.
if [ "$in_tree_requested" = off ] && ! python3 -c 'import json, sys; m = json.load(open(sys.argv[1])).get("in_tree"); sys.exit(0 if m is None or m == "off" or str(m).startswith("unsupported_fork") else 1)' "$out/in-tree.json"; then
  echo "error: the app reports in-tree pages $(cat "$out/in-tree.json"), not off: the Chromium gestures would time nothing" | tee "$out/error.txt"
  exit 0
fi
# golden.py drive waits for the window and for the launch layout to settle before its first scenario.
python3 "$here/golden.py" drive "$socket" "$out"
drive_status=$?
python3 "$here/app-rpc.py" "$socket" debug.cef 2>/dev/null \
  | python3 -c 'import json, sys; p = sys.argv[1]; d = json.load(open(p)); d["in_tree_after"] = json.load(sys.stdin).get("in_tree"); json.dump(d, open(p, "w"))' "$out/in-tree.json" \
  || true
exit "$drive_status"
