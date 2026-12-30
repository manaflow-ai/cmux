#!/usr/bin/env bash
# Typing into a very long chat that is streaming live, in cmux NEXT builds side by side on one Mac: the multi-second
# input delays and beachballs of a 7M-event coordinator chat (2026-11-30), as numbers one command reproduces.
#   cmux-ci run --class exclusive --measurement --display --label screen-eval-granted \
#     --script scripts/measure/beachball-long-chat.sh --ref <this script's sha> \
#     --arg=builds=4650637388201,4653689172001 [--arg=events=7000000] [--arg=rounds=2] [--arg=keys=20] \
#     --artifact .build/beachball-long-chat/report.json --artifact .build/beachball-long-chat/report.tgz --timeout 7200
#   builds=A,B,...  arms: NIGHTLY build numbers (the feed's cmux-nightly-next-macos-arm64-<N>.dmg), https DMG URLs,
#                   or app paths on the Mac; `nightly` is the feed's newest
#   events=N        events in the generated chat (default 7000000: Leo's biggest chat had 7.5M); coord-sim gen draws
#                   the rest of its shape (sizes, tools, subagents, turns) from its checked-in coordinator histograms
#   rounds=N        rounds (1 to 6, default 1); every round runs each arm once, the order rotating
#   keys=N          'm' + Delete pairs typed per arm and round (1 to 30, default 20)
#   gap-ms=MS       between keys (default 1500: a key's paint may take seconds, and the next key waits for it)
#   rate=R chunk=B  the live reply: R chunks a second of B bytes (default 20 and 200)
#   quiet-s=S       seconds of streaming with no keys before typing, inside the measured window (default 20)
#   head=SHA        one more arm: the cmux NEXT app built at SHA (a pull request's head; scripts/measure/app-at-commit.sh),
#                   labelled head-<sha12>; with head= and no builds= it is the only source
#   arm-env=E,E     each source runs once per E, E being K=V+K=V set in the app's environment (only the names
#                   fresh_home_launch_smoke.ARM_ENV_ALLOWED lets through, CMUX_NEXT_LARGE_CHAT_RENDERERS today);
#                   the arm's label gets .K_V
#   small-chat=1    a second, small generated chat (small-events=N, default 2000) opens as a tab beside the long one;
#                   the keys go into its composer while the long chat streams
# Per arm the app starts from a fresh home whose ~/.acpmux/sessions is an APFS clone of the generated chat
# (scripts/measure/beachball_long_chat.py), the chat opens as a tab and streams while keys are typed. Prints per arm
# and round:
#   BEACHBALL <arm> main_busy_pct <%>          the main thread's CPU share over the window (app.hangs); main_stall_pct: stalls past 50 ms
#   BEACHBALL <arm> long_frames_per_min <n>    the chat page's long frames (agent-page-flicker.ndjson)
#   BEACHBALL <arm> input_to_paint_ms n N p50 .. p95 ..   keypress to the glyph's first painted frame (ScreenCaptureKit)
#   BEACHBALL <arm> app_cpu_pct / app_rss_mb / daemon_cpu_pct / daemon_rss_mb   median p95 max, ps once a second
#   BEACHBALL <arm> renderer_cpu_pct / renderer_top_cpu_pct / renderer_count   the app's Chromium renderer helpers
#                   (all summed, the busiest one, how many), ps once a second
# then BEACHBALL-TABLE rows (build, metric, value, n runs). Exit 0 every arm measured, 1 one failed, 3 none could run.
# Each arm runs through screen-stream-eval.sh granted-step= (inside CmuxScreenEvalLauncher.app's Screen Recording and
# Accessibility: a step's own processes hold neither, so keypress-to-paint reads "blocked: no-echo"); on a Mac whose
# launcher lacks them the arm runs directly and measures everything but the keys.
set -uo pipefail
_cmux_measure_dmg_cache="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/measure/nightly-dmg-cache.sh"
if [[ -f "$_cmux_measure_dmg_cache" ]]; then
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  . "$_cmux_measure_dmg_cache"
else
  measure_download_nightly_dmg() { curl -fsSL --proto "=https" --retry 3 --retry-all-errors -A "${3:-cmux-measure/1}" -o "$2" "$1"; }
fi
if [[ "${1:-}" == --granted ]]; then
  # One arm under the grants (screen-stream-eval.sh granted-step= calls this): its arguments, one a line.
  cd "$(dirname "$0")/../.." || exit 3
  args=()
  while IFS= read -r line; do args+=("$line"); done <"${2:?--granted FILE}"
  exec python3 -I scripts/measure/beachball_long_chat.py ${args[@]+"${args[@]}"} 2>&1
fi
here="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$here"
out="$here/.build/beachball-long-chat"
rm -rf "$out"; mkdir -p "$out"
builds="" head="" arm_env="" small_chat=0 small_events=2000 events=7000000 rounds=1 keys=20 gap_ms=1500 rate=20 chunk=200 quiet_s=20
for arg in "$@"; do
  case "$arg" in
    builds=*) builds="${arg#builds=}" ;;
    events=*) events="${arg#events=}" ;;
    rounds=*) rounds="${arg#rounds=}" ;;
    keys=*) keys="${arg#keys=}" ;;
    gap-ms=*) gap_ms="${arg#gap-ms=}" ;;
    rate=*) rate="${arg#rate=}" ;;
    chunk=*) chunk="${arg#chunk=}" ;;
    quiet-s=*) quiet_s="${arg#quiet-s=}" ;;
    head=*) head="${arg#head=}" ;;
    arm-env=*) arm_env="${arg#arm-env=}" ;;
    small-chat=*) small_chat="${arg#small-chat=}" ;;
    small-events=*) small_events="${arg#small-events=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ "$events" =~ ^[0-9]+$ ]] && (( events >= 1000 )) || { echo "events= must be a number >= 1000" >&2; exit 2; }
[[ "$rounds" =~ ^[0-9]+$ ]] && (( rounds >= 1 && rounds <= 6 )) || { echo "rounds= must be 1 to 6" >&2; exit 2; }
[[ "$keys" =~ ^[0-9]+$ ]] && (( keys >= 1 && keys <= 30 )) || { echo "keys= must be 1 to 30" >&2; exit 2; }
[[ -z "$builds" && -z "$head" ]] && builds="4650637388201,nightly"
[[ -z "$head" || "$head" =~ ^[0-9a-f]{7,40}$ ]] || { echo "head= must be a commit sha" >&2; exit 2; }
[[ "$small_chat" == 0 || "$small_chat" == 1 ]] || { echo "small-chat= must be 0 or 1" >&2; exit 2; }
[[ "$small_events" =~ ^[0-9]+$ ]] && (( small_events >= 100 )) || { echo "small-events= must be a number >= 100" >&2; exit 2; }
[[ "$gap_ms" =~ ^[0-9]+$ ]] && (( gap_ms >= 30 && gap_ms <= 5000 )) || { echo "gap-ms= must be 30 to 5000" >&2; exit 2; }

# shellcheck source=app-at-commit.sh
. "$here/scripts/measure/app-at-commit.sh"
trap 'exit 143' TERM; trap 'exit 130' INT; trap 'exit 129' HUP
work="$(mktemp -d "${TMPDIR:-/tmp}/beachball-long-chat.XXXXXX")"
chmod 0755 "$work"
mkdir -p "$work/bin" "$work/dl"
cleanup() {
  local code=$?
  measure_remove_scratch "$work"
  echo "BEACHBALL-LOG disk free after: $(df -h "$here" | awk 'NR==2 {print $4}')"
  exit "$code"
}
trap cleanup EXIT
facts() { echo "$*" | tee -a "$out/facts.log"; }
facts "BEACHBALL host $(hostname -s) chip=\"$(sysctl -n machdep.cpu.brand_string)\" cores $(sysctl -n hw.ncpu) mem $(( $(sysctl -n hw.memsize) / 1073741824 ))G macOS $(sw_vers -productVersion)"
echo "BEACHBALL-LOG disk free before: $(df -h "$here" | awk 'NR==2 {print $4}')"
if ! session="$(python3 scripts/cmux-next/bench_launch.py session 2>&1)"; then
  echo "BEACHBALL no-gui-session: $session" >&2
  exit 3
fi

swiftc -O -swift-version 5 -o "$work/bin/keylat" scripts/measure/composer-key-latency.swift 2>&1 | tail -n 30
[ -x "$work/bin/keylat" ] || { echo "BEACHBALL could not build the keylat helper"; exit 3; }
started=$SECONDS
sim="$here/.build/coord-sim-target/release/coord-sim"
# rustup finds the workspace pin from Cargo's working directory.
if ! (cd "$here/cmux-tui/crates/coord-sim" && \
  cargo build --release -q --target-dir "$here/.build/coord-sim-target") 2>&1 | tail -n 20 || [[ ! -x "$sim" ]]; then
  echo "BEACHBALL could not build coord-sim"
  exit 3
fi
echo "BEACHBALL-LOG coord-sim built in $(( SECONDS - started )) s"
started=$SECONDS
"$sim" gen --out "$work/gen" --coordinators 1 --events "$events" --format acpmux --harness claude --seed 1 2>&1 | tail -n 5
sessions="$work/gen/acpmux-home/sessions"
[ -d "$sessions" ] || { echo "BEACHBALL coord-sim gen made no sessions folder"; exit 3; }
facts "BEACHBALL chat events $events bytes $(du -sk "$sessions" | cut -f1)K files $(find "$sessions" -type f | wc -l | tr -d ' ') gen_s $(( SECONDS - started ))"
small_sessions="-"
if [[ "$small_chat" == 1 ]]; then
  "$sim" gen --out "$work/gen-small" --coordinators 1 --events "$small_events" --format acpmux --harness claude --seed 2 2>&1 | tail -n 5
  small_sessions="$work/gen-small/acpmux-home/sessions"
  [ -d "$small_sessions" ] || { echo "BEACHBALL coord-sim gen made no small sessions folder"; exit 3; }
  facts "BEACHBALL small chat events $small_events bytes $(du -sk "$small_sessions" | cut -f1)K"
fi

source scripts/ci/lib/signing-runtime-guard.sh
cmux_signing_runtime_guard || exit 3

# Each arm's DMG once (a path is used as it is).
arms=()
[[ -n "$builds" ]] && IFS=',' read -r -a arms < <(printf '%s\n' "$builds")
sources=()
for arm in ${arms[@]+"${arms[@]}"}; do
  case "$arm" in
    /*) sources+=("$arm") ;;
    nightly|https://*|[0-9]*)
      url="$arm"
      if [[ "$arm" == nightly ]]; then
        url="$(curl -fsSL --proto '=https' --retry 3 -H "Cache-Control: no-cache" https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
          | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
      elif [[ "$arm" =~ ^[0-9]+$ ]]; then
        url="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$arm.dmg"
      fi
      name="$(basename "$url" .dmg)"
      measure_download_nightly_dmg "$url" "$work/dl/$name.dmg" "beachball-long-chat/1" "BEACHBALL" \
        || { echo "BEACHBALL $arm download failed ($url)"; exit 3; }
      facts "BEACHBALL arm $arm $url $(du -h "$work/dl/$name.dmg" | cut -f1)"
      sources+=("$work/dl/$name.dmg") ;;
    *) echo "BEACHBALL unknown arm $arm" >&2; exit 2 ;;
  esac
done
if [[ -n "$head" ]]; then
  git submodule update --init --depth 1 ghostty ghostty-next >/dev/null 2>&1 || true
  # The release-optimized bench configuration, with the Chromium engine required: the chat pages are Chromium's.
  head_app="$(CMUX_NEXT_REQUIRE_CEF=1 measure_app_at_commit "$head" benchhead "$work/at-head" --config bench)" \
    && [[ -d "$head_app" ]] \
    || { echo "BEACHBALL head $head did not build (log: $work/at-head.reload.log)"; tail -n 40 "$work/at-head.reload.log" 2>/dev/null; exit 3; }
  facts "BEACHBALL arm head-${head:0:12} $head $head_app"
  arms+=("head-${head:0:12}")
  sources+=("$head_app")
fi
# arm-env= crosses every source with each environment.
envs=()
arm_names=() arm_sources=() arm_envs=()
[[ -n "$arm_env" ]] && IFS=',' read -r -a envs < <(printf '%s\n' "$arm_env")
(( ${#envs[@]} )) || envs=("-")
for (( i = 0; i < ${#arms[@]}; i++ )); do
  for e in ${envs[@]+"${envs[@]}"}; do
    name="$(basename "${arms[$i]}" .dmg)"
    [[ "$e" != - ]] && name="$name.${e//=/_}"
    arm_names+=("$name"); arm_sources+=("${sources[$i]}"); arm_envs+=("$e")
  done
done

failed=0 measured=0
for (( round = 1; round <= rounds; round++ )); do
  for (( i = 0; i < ${#arm_names[@]}; i++ )); do
    j=$(( (i + round - 1) % ${#arm_names[@]} ))
    label="$(printf '%s' "${arm_names[$j]}" | tr -c 'A-Za-z0-9._-' '_')-r$round"
    echo "BEACHBALL-LOG round $round arm ${arm_names[$j]} env ${arm_envs[$j]} ($label)"
    printf '%s\n' "$here" "$out" "$work" "$work/bin/keylat" "$sessions" "$label" "${arm_sources[$j]}" "$keys" "$gap_ms" \
      "$rate" "$chunk" "$quiet_s" "${arm_envs[$j]}" "$small_sessions" >"$work/$label.args"
    GITHUB_WORKSPACE="$here" scripts/ci/frame-pacing/console-session.sh bash scripts/measure/screen-stream-eval.sh \
      granted-step=beachball-long-chat "granted-args=$work/$label.args" 2>&1 | tee -a "$out/run.log"
    rc=${PIPESTATUS[0]}
    if [ ! -f "$out/$label.json" ]; then
      echo "BEACHBALL-LOG $label: no grants route here (exit $rc): running it directly, keys unmeasured"
      GITHUB_WORKSPACE="$here" scripts/ci/frame-pacing/console-session.sh bash scripts/measure/beachball-long-chat.sh \
        --granted "$work/$label.args" 2>&1 | tee -a "$out/run.log"
      rc=${PIPESTATUS[0]}
    fi
    if [ -f "$out/$label.json" ]; then measured=$(( measured + 1 )); else failed=$(( failed + 1 )); fi
    echo "BEACHBALL-LOG $label driver exit $rc"
  done
done

python3 -I - "$out" <<'PY'
import json, re, statistics, sys
from pathlib import Path
out = Path(sys.argv[1])
runs = [json.loads(p.read_text()) for p in sorted(out.glob("*-r[0-9]*.json")) if not p.name.endswith(".keylat.json")]
facts = (out / "facts.log").read_text() if (out / "facts.log").exists() else ""
by_arm = {}
for run in runs:
    by_arm.setdefault(re.sub(r"-r\d+$", "", run["label"]), []).append(run)
num = lambda v: float(v) if isinstance(v, (int, float)) else None
rows = []
for arm, arm_runs in by_arm.items():
    version = arm_runs[0].get("version")
    for name in ("main_busy_pct", "main_stall_pct", "main_stalls_per_min", "main_stalls_over_250ms", "main_stall_max_ms",
                 "long_frames_per_min", "long_frame_ms_total", "open_tab_ms", "small_open_tab_ms"):
        values = [num(r.get("metrics", {}).get(name)) for r in arm_runs]
        values = [v for v in values if v is not None]
        if values:
            rows.append((arm, version, name, round(statistics.median(values), 1), len(values)))
    for name in ("input_to_paint_ms", "delete_to_paint_ms", "long_frame_ms", "app_cpu_pct", "app_rss_mb",
                 "daemon_cpu_pct", "daemon_rss_mb", "renderer_cpu_pct", "renderer_top_cpu_pct", "renderer_count"):
        for field in ("p50", "p95", "median", "max"):
            values = []
            for r in arm_runs:
                text = str(r.get("metrics", {}).get(name, ""))
                m = re.search(rf"\b{field} ([0-9.]+)", text)
                if m:
                    values.append(float(m.group(1)))
            if values:
                rows.append((arm, version, f"{name}.{field}", round(statistics.median(values), 1), len(values)))
for row in rows:
    print("BEACHBALL-TABLE " + " | ".join(str(x) for x in row))
(out / "report.json").write_text(json.dumps({"facts": facts.splitlines(), "rows": [
    {"build": a, "version": v, "metric": m, "value": x, "n": n} for a, v, m, x, n in rows], "runs": runs}, indent=2,
    default=str))
PY
tar -czf "$work/report.tgz" -C "$out" . 2>/dev/null && mv "$work/report.tgz" "$out/report.tgz"
(( measured == 0 )) && exit 3
(( failed > 0 )) && exit 1
exit 0
