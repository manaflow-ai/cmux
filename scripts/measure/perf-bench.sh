#!/usr/bin/env bash
# xbench (msg 2654): cmux NEXT against Chrome, Helium, Ardia, Dia and Safari on
# the rows of Ardia's 2026-10-19 comparison (power idle hidden/in view,
# scrolling, video, switching tabs; cold launch; new tab first paint; idle
# wakeups and CPU at 20 tabs; memory at 1/10/20 tabs). Method and rows:
# scripts/perf-bench/README.md. Run alone on an idle mini (it launches apps):
#   cmux-ci run --class exclusive --measurement --label bench \
#     --script scripts/measure/perf-bench.sh --ref SHA --artifact artifacts/perf-bench/results.json \
#     [--arg=rounds=3] [--arg=launches=2] [--arg=idle=60] [--arg=active=30] [--arg=cmux=build|nightly]
#     [--arg=browsers=cmux-chromium,cmux-webkit,cmux-terminal,cmux-budget,chrome,helium,ardia,dia,safari] [--arg=gate=1]
#     [--arg=tabswitch=chromium,webkit,markdown,chat] [--arg=tabcounts=2,10,30] [--arg=palette=on|off]
#     [--arg=panedrag=on|off] [--arg=panecounts=2,8,30] [--arg=transcriptfling=on|off]
#     [--arg=budgets=scripts/perf-bench/budgets.json] [--arg=bench_config=debug|bench] [--arg=app_config=release|bench]
# app_config= (default release) is the measured app's build. bench keeps Release optimization and compiles in
# the debug.* control surface (reload.sh --config bench), so the budget scenario's waker lines (debug.wakeups)
# name who wakes the app instead of "not read: method_not_found".
# tabswitch= (default on; tabswitch=off skips it) also builds a tagged Debug app at this checkout and
# runs scripts/cmux-next/tab-switch-matrix.py: real-window tab switch end to end (input event to
# commit) per tab kind at each count, as a "Tab switch" section of BENCH.md and gate rows.
# palette= (default on) runs a182's scripts/cmux-next/palette-open-stages.py on the same Debug app:
# Cmd-Shift-P and Cmd-P key-down to the committed frame from each surface ("Palette open" rows).
# panedrag= (default on) runs scripts/ci/frame-pacing/pane_drag.py on the same Debug app (RFD 0022 item 1): tab drags
# and pane-header drags through the real mouse path at panecounts= panes of mixed kinds; input to move, frames over
# 8.33 ms, blank frames per drop and layout jumps, as a "Pane and tab drag" section of BENCH.md. Report only.
# transcriptfling= (default on) runs webviews/bench/transcript-fling.bench.ts at 3,000 rows in headless Chromium on
# this Mac (RFD 0121 item 2: the native transcript's "before"): fling frame interval p50/p95/max, frames over
# 8.33 ms and blank frames per arm (the shipped React transcript, plain DOM rows, a text floor), as a "Transcript
# fling" section of BENCH.md. Report only.
# cmux=build (default) builds a Release app at this checkout; cmux=nightly
# measures the latest nightly-next DMG. gate=1 fails the step when a cmux row
# is worse than scripts/perf-bench/baseline/<chip>-macos<major>.json by more
# than 15 % (and the unit's floor). Output: BENCH.md in the log,
# artifacts/perf-bench/{results.json,BENCH.md}.
#
# suite=tabs (Leo, 2026-11-20, ask-9176875aef): idle RAM, CPU and GPU at 1, 10 and 50 tabs, cmux NEXT
# against Microsoft Edge (Microsoft's stable package, fetch_browsers.py), the same local page in every tab
# (xbench.py --scenario idle-tabs). No Debug build, no launches or other rows:
#   cmux-ci run --class exclusive --measurement --label bench --script scripts/measure/perf-bench.sh --ref SHA \
#     --arg=suite=tabs [--arg=cmux=nightly] [--arg=idle_tabs=1,10,50] [--arg=browsers=cmux-chromium,edge,chrome]
#     [--arg=rounds=3] [--arg=idle=60] [--arg=settle=30] --artifact artifacts/perf-bench/results.json
#
# suite=parity (CHROME PARITY BENCH, m91): cmux NEXT (a Release app at this checkout) against the host's own
# Google Chrome stable (/Applications/Google Chrome.app; the bench installs nothing), real HID input and
# ScreenCaptureKit frames, every interaction light and under load, at 120 Hz. Method: scripts/perf-bench/README.md
# "Chrome parity". Only rounds=, cmux=build, maxload= and the parity_* args apply:
#   cmux-ci run --class exclusive --display --measurement --target-worker cmux22 \
#     --script scripts/measure/perf-bench.sh --ref SHA --arg=suite=parity --artifact artifacts/perf-bench/parity.json \
#     [--arg=rounds=2] [--arg=parity_rows=key-field,...] [--arg=parity_loads=light,load] [--arg=vdisplay=120x1]
#     [--arg=geometry=FILE.json]
# --display: the step needs a console session (real HID input and screen capture); no --pool (the
# perf-lead reservation was lifted 2026-11-06). Output: PARITY.md in the log, artifacts/perf-bench/{parity.json,PARITY.md,parity-results.jsonl}. A FAIL row
# never fails the step (a bench, not a gate).
set -euo pipefail
suite=xbench parity_rows="" parity_loads="light,load" vdisplay="" geometry=""
rounds=3 launches=2 idle=60 active=30 settle=30 cmux=build gate=0 maxload=4 bench_config=debug app_config=release
tabswitch="chromium,webkit,markdown,chat" tabcounts="2,10,30" palette=on budgets=scripts/perf-bench/budgets.json
panedrag=on panecounts="2,8,30" transcriptfling=on idle_tabs="1,10,50" browsers_set=0
browsers="cmux-chromium,cmux-webkit,cmux-terminal,cmux-budget,chrome,helium,ardia,dia,safari"
prism_commit="" prism_repo=https://github.com/manaflow-ai/cmux-infra.git prism_rounds=2 prism_bench=""
for arg in "$@"; do
  case "$arg" in
    bench_config=*) bench_config="${arg#bench_config=}" ;;
    app_config=*) app_config="${arg#app_config=}" ;;
    suite=*) suite="${arg#suite=}" ;;
    parity_rows=*) parity_rows="${arg#parity_rows=}" ;;
    parity_loads=*) parity_loads="${arg#parity_loads=}" ;;
    vdisplay=*) vdisplay="${arg#vdisplay=}" ;;
    geometry=*) geometry="${arg#geometry=}" ;;
    rounds=*) rounds="${arg#rounds=}" ;;
    launches=*) launches="${arg#launches=}" ;;
    idle=*) idle="${arg#idle=}" ;;
    active=*) active="${arg#active=}" ;;
    settle=*) settle="${arg#settle=}" ;;
    cmux=*) cmux="${arg#cmux=}" ;;
    gate=*) gate="${arg#gate=}" ;;
    maxload=*) maxload="${arg#maxload=}" ;;
    browsers=*) browsers="${arg#browsers=}"; browsers_set=1 ;;
    idle_tabs=*) idle_tabs="${arg#idle_tabs=}" ;;
    tabswitch=*) tabswitch="${arg#tabswitch=}" ;;
    tabcounts=*) tabcounts="${arg#tabcounts=}" ;;
    palette=*) palette="${arg#palette=}" ;;
    panedrag=*) panedrag="${arg#panedrag=}" ;;
    panecounts=*) panecounts="${arg#panecounts=}" ;;
    transcriptfling=*) transcriptfling="${arg#transcriptfling=}" ;;
    budgets=*) budgets="${arg#budgets=}" ;;
    prism_commit=*) prism_commit="${arg#prism_commit=}" ;;
    prism_repo=*) prism_repo="${arg#prism_repo=}" ;;
    prism_rounds=*) prism_rounds="${arg#prism_rounds=}" ;;
    prism_bench=*) prism_bench="${arg#prism_bench=}" ;;
    *) echo "perf-bench.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
cd "$(git rev-parse --show-toplevel)"

# Prism checkout measurement arm.  It deliberately lives behind this already-reviewed,
# allowlisted measurement entry so the fleet controller can run a temporary benchmark
# commit without changing the Prism product tree.  The arm owns its sparse APFS image,
# source clone and artifact, and leaves the existing xbench/parity paths untouched.
if [ "$suite" = prism ]; then
  [ -n "$prism_commit" ] || { echo "perf-bench.sh: suite=prism requires prism_commit=FULL_SHA" >&2; exit 2; }
  case "$prism_rounds" in ''|*[!0-9]*) echo "perf-bench.sh: prism_rounds must be a positive integer" >&2; exit 2 ;; esac
  [ "$prism_rounds" -gt 0 ] || { echo "perf-bench.sh: prism_rounds must be positive" >&2; exit 2; }
  artifact="$PWD/artifacts/prism-wt-results.json"
  work="$PWD/.build/prism-wt-bench"
  rm -rf "$work"
  mkdir -p "$work" "$(dirname "$artifact")"
  image="$work/prism-bench.sparseimage"
  mount="$work/mount"
  source="$work/cmux-infra"
  mounted=0
  cleanup_prism() {
    if [ "$mounted" = 1 ]; then
      hdiutil detach "$mount" -force -quiet >/dev/null 2>&1 || true
    fi
    rm -rf "$work"
  }
  trap cleanup_prism EXIT
  hdiutil create -quiet -type SPARSE -size 32g -fs APFS -volname prism-bench "$image"
  mkdir -p "$mount"
  hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$mount" "$image" >/dev/null
  mounted=1
  git clone --quiet --filter=blob:none --no-checkout "$prism_repo" "$source"
  git -C "$source" fetch --quiet origin "$prism_commit"
  git -C "$source" checkout --quiet --detach "$prism_commit"
  bench="$prism_bench"
  if [ -z "$bench" ]; then
    bench="$(command -v prism-bench 2>/dev/null || true)"
  fi
  if [ -z "$bench" ] && [ -x /Users/cmux/.local/bin/prism-bench ]; then
    bench=/Users/cmux/.local/bin/prism-bench
  fi
  [ -x "$bench" ] || { echo "perf-bench.sh: prism-bench executable not found" >&2; exit 2; }
  [ -f "$source/tools/bench_wt_prism_checkout.py" ] || {
    echo "perf-bench.sh: pinned cmux-infra commit has no tools/bench_wt_prism_checkout.py" >&2; exit 2;
  }
  python3 "$source/tools/bench_wt_prism_checkout.py" "$mount" "$source" "$prism_commit" "$bench" \
    --rounds "$prism_rounds" > "$artifact"
  cat "$artifact"
  exit 0
fi

# Steps run with a per-step HOME; the account's user-level tools (bun and node for the
# Debug build's web bundles) live under its real home.
account_home="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
for tool_dir in "$account_home/.bun/bin" "$account_home/.local/node/bin"; do
  [ -n "$account_home" ] && [ -d "$tool_dir" ] && export PATH="$tool_dir:$PATH"
done
sha="$(git rev-parse HEAD)"
out="artifacts/perf-bench"
work=".build/perf-bench"
# A launched nightly installs a read-only copy of itself under the profile home; make the trees
# writable first so a previous run's leftovers are removable.
chmod -R u+w "$out" "$work" /private/tmp/xbench 2>/dev/null || true
rm -rf "$out" "$work" /private/tmp/xbench
mkdir -p "$out" "$work"
chip="$(sysctl -n machdep.cpu.brand_string)"
echo "PERF-BENCH-MACHINE host=$(scutil --get ComputerName 2>/dev/null || hostname) sha=$sha model=$(sysctl -n hw.model) chip=\"$chip\" cores=$(sysctl -n hw.ncpu) ram_gb=$(( $(sysctl -n hw.memsize) / 1073741824 )) macos=$(sw_vers -productVersion) load=\"$(uptime | sed 's/.*load averages*: //')\""

case "$suite" in
  xbench | parity | tabs) ;;
  *) echo "perf-bench.sh: suite=xbench, suite=tabs or suite=parity" >&2; exit 2 ;;
esac
scenario=full
if [ "$suite" = tabs ]; then
  scenario=idle-tabs
  [ "$browsers_set" = 1 ] || browsers="cmux-chromium,edge"
fi
case "$app_config" in
  release | bench) ;;
  *) echo "perf-bench.sh: app_config=release or app_config=bench" >&2; exit 2 ;;
esac
[ "$suite" = parity ] && [ "$rounds" = 3 ] && rounds=2
[ "$suite" = parity ] && [ "$maxload" = 4 ] && maxload=2
debug=0
{ [ "$suite" = xbench ] && { [ "$tabswitch" != off ] || [ "$palette" != off ] || [ "$panedrag" != off ]; }; } && debug=1
if [ "$cmux" = build ] || [ "$debug" = 1 ]; then
  # A fleet step checks out no submodules (only their empty gitlink directories): the app build needs
  # Ghostty's headers, the ghostty-next tree and GhosttyKit.xcframework (as scripts/measure/tab-switch.sh).
  for sub in ghostty ghostty-next; do
    [ -e "$sub/.git" ] || git submodule update --init --depth 1 "$sub" >/dev/null
  done
  if [ ! -f GhosttyKit.xcframework/Info.plist ]; then
    rm -rf GhosttyKit.xcframework
    if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
      export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
    fi
    ./scripts/download-prebuilt-ghosttykit.sh
  fi
  # The web bundles need the bun webviews/package.json pins; the account's ~/.bun may hold an older one
  # (M6 minis 2026-10-31: 1.3.6-1.4.2, webviews pins 1.4.4). The build gets its own checked copy, first on
  # PATH, as an absolute path: the web builders cd into webviews/ before they run bun.
  RUNNER_TEMP="$PWD/$work" GITHUB_PATH="$PWD/$work/bun-path" ./scripts/cmux-next/private-bun.sh
  PATH="$(tail -n 1 "$work/bun-path"):$PATH"
  export PATH
fi

apps=()
case "$cmux" in
  build)
    CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag perfbench --config "$app_config" 2>&1 | tee "$work/reload.log" \
      || { tail -n 80 "$work/reload.log"; exit 1; }
    app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$work/reload.log" | tail -n 1)"
    [[ -n "$app" && -d "$app" ]] || { echo "perf-bench: reload printed no app path" >&2; tail -n 40 "$work/reload.log"; exit 1; }
    apps+=(--app "cmux=$app")
    ;;
  nightly) [ "$suite" = parity ] && { echo "perf-bench.sh: suite=parity needs cmux=build" >&2; exit 2; } ;;
  *) echo "perf-bench.sh: cmux=build or cmux=nightly" >&2; exit 2 ;;
esac
if [ "$suite" = parity ]; then
  # The Chrome terminal arm loads xterm.js from the repo's cmux-tui web frontend (no download at run time
  # past the frozen lockfile); without it that row is "not run".
  if [ ! -f cmux-tui/frontends/web/node_modules/@xterm/xterm/lib/xterm.js ]; then
    (cd cmux-tui/frontends/web && bun install --frozen-lockfile >/dev/null 2>&1) \
      || echo "PERF-BENCH-PARITY no xterm.js: bun install failed in cmux-tui/frontends/web"
  fi
  parity_args=(--cmux "$app" --out "$work/parity" --rounds "$rounds" --loads "$parity_loads" --max-load "$maxload"
    --cmux-sha "$sha")
  [ -n "$parity_rows" ] && parity_args+=(--rows "$parity_rows")
  [ -n "$vdisplay" ] && parity_args+=(--vdisplay "$vdisplay")
  [ -n "$geometry" ] && parity_args+=(--geometry "$geometry")
  python3 scripts/perf-bench/chrome_parity.py run "${parity_args[@]}" || echo "PERF-BENCH-PARITY run exit $?"
  [ -f "$work/parity/results.jsonl" ] && cp "$work/parity/results.jsonl" "$out/parity-results.jsonl"
  python3 scripts/perf-bench/chrome_parity.py report --out "$work/parity" --md "$out/PARITY.md" --json "$out/parity.json"
  exit $?
fi
want=()
for name in chrome edge helium ardia dia; do
  [[ ",$browsers," == *",$name,"* ]] && want+=("$name")
done
[ "$cmux" = nightly ] && want+=(cmux-nightly)
if [ "${#want[@]}" -gt 0 ]; then
  while IFS= read -r line; do
    case "$line" in
      cmux-nightly=*) apps+=(--app "cmux=${line#cmux-nightly=}") ;;
      *=*) apps+=(--app "$line") ;;
    esac
  done < <(python3 scripts/perf-bench/fetch_browsers.py ${want[@]+"${want[@]}"})
fi

status=0
python3 scripts/perf-bench/xbench.py run --out "$work/run" ${apps[@]+"${apps[@]}"} --browsers "$browsers" \
  --rounds "$rounds" --launches "$launches" --idle "$idle" --active "$active" --settle "$settle" \
  --max-load "$maxload" --cmux-ref "$sha" --budgets "$budgets" --scenario "$scenario" --tab-counts "$idle_tabs" \
  || status=$?
switch_json=""
if [ "$debug" = 1 ]; then
  # The matrix and the palette timing drive debug.key / debug.tab_switch / debug.timings, which only a
  # tagged Debug build answers. One build serves both.
  # The tab switch and palette rows drive debug.* commands: bench_config=bench (default debug) builds that
  # app optimized with the commands kept (reload.sh --config bench).
  if CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag pbswitch --config "$bench_config" 2>&1 | tee "$work/reload-switch.log"; then
    switch_app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$work/reload-switch.log" | tail -n 1)"
    if [ "$tabswitch" != off ]; then
      mkdir -p "$work/switch"
      python3 scripts/cmux-next/tab-switch-matrix.py --tag pbswitch --app "$switch_app" --kinds "$tabswitch" \
        --counts "$tabcounts" --json "$out/tab-switch.json" --out "$work/switch" || true
      [ -f "$out/tab-switch.json" ] && switch_json="--tabswitch $out/tab-switch.json"
    fi
    if [ "$palette" != off ]; then
      mkdir -p "$work/palette"
      python3 scripts/cmux-next/palette-open-stages.py --tag pbswitch --app "$switch_app" --no-gate \
        --out "$work/palette" --json "$out/palette-open.json" || true
      [ -f "$out/palette-open.json" ] && switch_json="$switch_json --palette $out/palette-open.json"
    fi
    if [ "$panedrag" != off ]; then
      mkdir -p "$work/panedrag"
      # Its own deadline (--deadline), and a report only: a failed run leaves the section out, never the step red.
      python3 scripts/ci/frame-pacing/pane_drag.py --app "$switch_app" --counts "$panecounts" \
        --out "$work/panedrag" --json "$out/pane-drag.json" || echo "PERF-BENCH-PANEDRAG run exit $?"
      [ -f "$out/pane-drag.json" ] && switch_json="$switch_json --panedrag $out/pane-drag.json"
    fi
  else
    echo "PERF-BENCH-TABSWITCH tagged Debug build failed:"; tail -n 40 "$work/reload-switch.log"; status=1
  fi
fi
if [ "$suite" = xbench ] && [ "$transcriptfling" != off ]; then
  # Report only, under its own bound: a failed run leaves the section saying so, never the step red.
  (cd webviews && { [ -d node_modules ] || bun install --frozen-lockfile >/dev/null; } &&
    ROWS=3000 TRANSCRIPT_ROWS=3000 TRANSCRIPT_FLING_OUT="$PWD/../$out/transcript-fling.jsonl" \
      perl -e 'alarm shift; exec @ARGV' 900 bun bench/transcript-fling.bench.ts) \
    || echo "PERF-BENCH-TRANSCRIPTFLING run exit $?"
  [ -f "$out/transcript-fling.jsonl" ] && switch_json="$switch_json --transcriptfling $out/transcript-fling.jsonl"
fi
# shellcheck disable=SC2086 # switch_json is empty or flags with their paths
python3 scripts/perf-bench/xbench.py report --out "$work/run" --md "$out/BENCH.md" --json "$out/results.json" $switch_json || status=$?
slug="$(echo "$chip" | tr 'A-Z ' 'a-z-' | tr -cd 'a-z0-9-')-macos$(sw_vers -productVersion | cut -d. -f1)"
echo "PERF-BENCH-BASELINE-KEY $slug"
if [ "$gate" = 1 ]; then
  baseline="scripts/perf-bench/baseline/$slug.json"
  if [ -f "$baseline" ]; then
    python3 scripts/perf-bench/xbench.py gate --results "$out/results.json" --baseline "$baseline" || status=$?
  else
    echo "PERF-BENCH-GATE SKIP no baseline $baseline"
  fi
fi
exit "$status"
