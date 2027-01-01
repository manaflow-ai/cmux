#!/usr/bin/env bash
# The perf goals' always-available reading on a fleet VM: a recorded transcript replayed into the real pane
# (webviews/bench/replay-under-load.bench.ts, read through the #50373 frame tally) while `stress-ng --cpu $((4*nproc))`
# loads the machine, the load Leo's goals name ("while the Mac's load is at least 4x its cores").
#
# Leo, 2026-11-23 (relayed): "Run the #50373 frame tally against a replayed transcript in a headless nightly on a GCP
# VM with stress-ng at 4x cores, and get frame_p95_ms and renderer_main_busy_pct publishing from there on every sensor
# pass, with the [his Mac's] reading as a second series."
#
#   scripts/measure/replay-under-load.sh [--out FILE] [--cores N] [--seconds 60] [--rate 40] [--log FILE] [--profile] [--renders] [--rows] [--trace FILE]
#     [--painter react|dom-floor|worker|native] [--history-rows N]   (bench-only viewport painter A/B: webviews/bench/support/viewportPainter.ts; native = Experiments nativeTranscript)
#     [--load-qos default|utility|background]
#     [--hidden-page off|rebuild|hold]   (a hidden chat page under the replay, with or without hiddenRebuild.ts's reload)
#
# --load-qos runs the load (and only the load: never the app, Chromium or the bench) in a lower scheduling class, to
# ask whether the pane's frames are slow from the work itself or from sharing the CPUs with batch work at one priority.
# background: SCHED_IDLE on Linux (chrt --idle 0), `taskpolicy -b` on macOS; utility: nice 10 on Linux,
# `taskpolicy -c utility` on macOS. default (no flag) changes nothing. The reading records it as load_qos.
#
# macOS (a fleet Mac, never Leo's): no flock, nproc, /proc or taskset there, so the lock is a mkdir, the CPU count and
# load average come from sysctl, load_per_core is load_1m over the cores, and --cores is refused (no CPU pinning).
#
# --cores N runs the load and the replay on the first N CPUs only (taskset), so a shared VM gives up N cores, not all
# of them; nproc inside is N and stress-ng runs 4*N workers there. Without it the whole machine is loaded: only a VM
# that runs nothing else (never Leo's Macs: no load or suites there).
# Writes one JSON document (perf-vm-replay/v1) to --out (default artifacts/replay-under-load/reading.json): the
# bench's reading plus load_1m, cores (the CPUs the run had), load_per_core (the stress workers and the run's own
# threads over those CPUs, sampled from /proc while the replay ran), stressors, commit, host. Exit 0 with a reading,
# 1 when the bench failed (the document then has `error`), 2 on bad arguments.
set -uo pipefail
# realpath -m is GNU-only: macOS's realpath takes only -q, so a Mac fleet step died at its first path flag
# (2026-11-30, step 5ca89cc230ba3684342d935c: "realpath: illegal option -- m"). Python's realpath resolves a
# path that need not exist, as -m does, on both.
realpath_m() { python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1"; }
root="$(git rev-parse --show-toplevel)"
out="$root/artifacts/replay-under-load/reading.json"
cores=""
load_qos=default
profile=0
trace=""
painter=""
bench_args=()
while [ $# -gt 0 ]; do
  case "$1" in
    # Paths are resolved here, from the caller's directory: the run cds into webviews/ below, where a relative
    # --out landed in webviews/ instead (run 46146790475 wrote no artifacts/vfp95/run.json).
    --out) out="$(realpath_m "$2")"; shift 2 ;;
    --cores) cores="$2"; shift 2 ;;
    --load-qos) load_qos="$2"; shift 2 ;;
    --log) bench_args+=("$1" "$(realpath_m "$2")"); shift 2 ;;
    --painter) painter="$2"; bench_args+=("$1" "$2"); shift 2 ;;
    --seconds|--rate|--warm|--history-rows|--hidden-page) bench_args+=("$1" "$2"); shift 2 ;;
    --trace) trace="$(realpath_m "$2")"; bench_args+=("$1" "$trace"); shift 2 ;;
    --profile) bench_args+=("$1"); profile=1; shift ;;
    # The bench's RENDERS=1 counts (which renders took a new snapshot, which memo missed) as a flag: a fleet step's
    # env allowlist refuses RENDERS, so a Mac run could not ask for them (2026-11-30).
    --renders) export RENDERS=1; shift ;;
    # The bench's rows-touched vs rows-visible block (off by default: it turns the page's perf counters on, so that
    # run's busy % and frame numbers are not the sensor's). Not with --renders: both drain the same counters.
    --rows) bench_args+=("$1"); shift ;;
    *) echo "usage: replay-under-load.sh [--out FILE] [--cores N] [--seconds 60] [--rate 40] [--log FILE] [--profile] [--renders] [--rows] [--trace FILE] [--painter ARM] [--history-rows N] [--hidden-page ARM] [--load-qos CLASS]" >&2; exit 2 ;;
  esac
done
case "$load_qos" in
  default|utility|background) ;;
  *) echo "replay-under-load.sh: --load-qos takes default, utility or background" >&2; exit 2 ;;
esac
darwin=""
[ "$(uname -s)" = Darwin ] && darwin=1
if [ -n "$cores" ] && [ -n "$darwin" ]; then
  echo "replay-under-load.sh: --cores pins CPUs with taskset, which macOS has no equivalent for: run without it" >&2; exit 2
fi
if [ -n "$cores" ] && [ -z "${REPLAY_UNDER_LOAD_PINNED:-}" ]; then
  [[ "$cores" =~ ^[1-9][0-9]*$ ]] || { echo "replay-under-load.sh: --cores takes a positive count" >&2; exit 2; }
  export REPLAY_UNDER_LOAD_PINNED=1
  exec taskset -c "0-$((cores - 1))" "$0" --out "$out" --load-qos "$load_qos" ${bench_args[@]+"${bench_args[@]}"}
fi
# One run at a time per machine: two runs on the same CPUs load each other (2x the stress workers, two Chromiums), so
# each reads the other's load as its own (2026-11-27: two A/B copies overlapped on CPUs 0-7 and read load_per_core
# 3.2 to 6.1 and p95 66.7 to 83.3 between arms of one change). Every run, the sensor timer's too, waits here for the
# one before it. A caller already holding the lock on fd 9 (`( flock 9; replay-under-load.sh ... ) 9>LOCK`) has it.
lock="${REPLAY_UNDER_LOAD_LOCK:-/tmp/replay-under-load.lock}"
lock_dir=""
if ! command -v flock >/dev/null 2>&1; then
  # No flock (macOS): a mkdir is atomic; a lock whose holder PID is gone is stale and taken over.
  waited=0
  until mkdir "$lock.d" 2>/dev/null; do
    holder="$(cat "$lock.d/pid" 2>/dev/null)"
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then rm -rf "$lock.d"; continue; fi
    [ "$waited" -ge "${REPLAY_UNDER_LOAD_LOCK_WAIT:-3600}" ] && { echo "replay-under-load.sh: another run held $lock.d past the wait" >&2; exit 1; }
    sleep 5; waited=$((waited + 5))
  done
  echo $$ >"$lock.d/pid"
  lock_dir="$lock.d"
elif [ "$(readlink "/proc/$$/fd/9" 2>/dev/null)" = "$lock" ] && flock -n 9; then
  :
else
  exec 9>>"$lock"
  flock -w "${REPLAY_UNDER_LOAD_LOCK_WAIT:-3600}" 9 || { echo "replay-under-load.sh: another run held $lock past the wait" >&2; exit 1; }
fi
mkdir -p "$(dirname "$out")"
work="$(mktemp -d)"
stress_pid=""
cleanup() {
  [ -n "$stress_pid" ] && kill "$stress_pid" 2>/dev/null && wait "$stress_pid" 2>/dev/null
  rm -rf "$work"
  [ -n "$lock_dir" ] && rm -rf "$lock_dir"
}
trap cleanup EXIT

if ! command -v stress-ng >/dev/null 2>&1; then
  sudo -n apt-get install -y stress-ng >"$work/apt.log" 2>&1 || true
fi
# A runner with neither stress-ng nor root to install it (the fleet's CI runners) loads its CPUs with plain shell busy
# loops instead: the same 4*nproc runnable threads, without matrixprod's cache pressure. The reading names which ran
# (ported from cmux#56545, whose lane went idle).
load_tool=stress-ng
command -v stress-ng >/dev/null 2>&1 || load_tool=busy-loops
if [ -n "$darwin" ]; then n="$(sysctl -n hw.ncpu)"; else n="$(nproc)"; fi
stressors=$((4 * n))
cd "$root/webviews" || exit 1
# Installed means the bench's own imports resolve: a node_modules a partial or other-branch install left lacks
# playwright, and the run then failed at import ("Cannot find package 'playwright'").
[ -d node_modules/playwright ] && [ -d node_modules/vite ] || bash ../scripts/ci/bun-install.sh --frozen-lockfile >"$work/install.log" 2>&1 \
  || { tail -20 "$work/install.log" >&2; exit 1; }
# The pages' generated/strings.json files are gitignored and written only by the install's best-effort postinstall,
# so a kept node_modules (the timer's every run after the first) builds without them. Write them every run.
bun scripts/pages/gen-strings.mjs >"$work/strings.log" 2>&1 || { tail -20 "$work/strings.log" >&2; exit 1; }
# The bench launches what the tests launch (webviews/bench/browsers.ts, since #70812): the pinned chrome-headless-shell
# at CMUX_CHROME_HEADLESS_SHELL, else the system Chrome. A fresh Linux pool worker has neither, so the perf-vm-replay
# fleet job failed at launch ("Chromium distribution 'chrome' is not found at /opt/google/chrome/chrome") and
# published no number. Fetch them here and export the shell's path, as scripts/ci/web-bisect-probe.sh does.
if [ -z "$darwin" ] && [ -z "${CMUX_CHROME_HEADLESS_SHELL:-}" ]; then
  chrome_out="$(bash ../scripts/ci/ensure-system-chrome.sh 2>"$work/chrome.log")" || { tail -20 "$work/chrome.log" >&2; exit 1; }
  shell_line="$(printf '%s\n' "$chrome_out" | grep '^CMUX_CHROME_HEADLESS_SHELL=' | tail -1 || true)"
  [ -n "$shell_line" ] && export CMUX_CHROME_HEADLESS_SHELL="${shell_line#CMUX_CHROME_HEADLESS_SHELL=}"
fi

# Prebuild the production Vite agent-pane bundle BEFORE starting the 4*nproc CPU stressors.
# Building Vite inside replay-under-load.bench.ts under 4x CPU saturation stretched a ~20 s build into 180-230 s.
# Skipped for --profile/--trace (unminified build), --painter dom-floor, or caller-supplied CMUX_BENCH_PANE_DIR.
if [ "$profile" -eq 0 ] && [ -z "$trace" ] && [ "$painter" != dom-floor ] \
  && [ -z "${CMUX_BENCH_PANE_DIR:-}" ] && [ -f bench/support/prebuild.ts ]; then
  if bun bench/support/prebuild.ts pane "$work/shared-pane" >"$work/prebuild.log" 2>&1; then
    export CMUX_BENCH_PANE_DIR="$work/shared-pane"
  fi
fi

# The class the load runs in (--load-qos); empty for default.
load_wrap=()
if [ "$load_qos" != default ]; then
  if [ "$(uname -s)" = Darwin ]; then
    if [ "$load_qos" = background ]; then load_wrap=(taskpolicy -b); else load_wrap=(taskpolicy -c utility); fi
  elif [ "$load_qos" = background ]; then
    load_wrap=(chrt --idle 0)
  else
    load_wrap=(nice -n 10)
  fi
fi
# The load first, by PID (this script started it; cleanup stops only it), and enough of it to be running before the
# replay's warm-up ends.
if [ "$load_tool" = stress-ng ]; then
  ${load_wrap[@]+"${load_wrap[@]}"} stress-ng --cpu "$stressors" --cpu-method matrixprod --timeout 900s --quiet >"$work/stress.log" 2>&1 &
else
  # One parent for every loop: cleanup's kill of this PID makes it stop its own jobs and nothing else.
  ${load_wrap[@]+"${load_wrap[@]}"} bash -c 'trap "kill \$(jobs -p) 2>/dev/null; exit 0" TERM INT
    for _ in $(seq "$1"); do (while :; do :; done) & done
    sleep 900 & wait $!; kill $(jobs -p) 2>/dev/null' _ "$stressors" \
    >"$work/stress.log" 2>&1 &
fi
stress_pid=$!
sleep 10
# Runnable threads on our CPUs while the replay runs: every 5 s, the threads of this run's process tree in state R,
# over nproc. /proc/loadavg is the host's, which on a --cores run also counts what the rest of the VM runs.
# A thread is ours when its CPU list is this run's, read from this shell: a caller may pin the run to any CPUs (the
# VM sensor pins to the quietest ones, e.g. 3,5,9-14), and a fixed 0-(n-1) then matched nothing and read 0.0.
allowed="$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' /proc/$$/status 2>/dev/null)"
(
  while :; do
    r=0
    for task in /proc/[0-9]*/task/[0-9]*/stat; do
      read -r line 2>/dev/null <"$task" || continue
      rest="${line##*) }"
      [ "${rest:0:1}" = "R" ] || continue
      pid="${task#/proc/}"; pid="${pid%%/*}"
      grep -qsxF "Cpus_allowed_list:	$allowed" "/proc/$pid/status" && r=$((r + 1))
    done
    echo "$r" >>"$work/runnable"
    sleep 5
  done
) &
sampler=$!
status=0
bun bench/replay-under-load.bench.ts --out "$work/bench.json" ${bench_args[@]+"${bench_args[@]}"} >"$work/bench.log" 2>&1 || status=1
kill "$sampler" 2>/dev/null; wait "$sampler" 2>/dev/null
if [ -n "$darwin" ]; then
  load1="$(sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1}')"
else
  read -r load1 _ </proc/loadavg
fi
# --trace: the stress load stops first, then the attribution reads the trace here (streamed, so a big trace stays out
# of memory), and the trace is kept gzipped beside it (TRACE.gz) for a fleet step's --artifact.
if [ -n "$trace" ] && [ -s "$trace" ]; then
  [ -n "$stress_pid" ] && kill "$stress_pid" 2>/dev/null && wait "$stress_pid" 2>/dev/null
  stress_pid=""
  ls -l "$trace" >&2
  python3 -I "$root/scripts/measure/replay-attribution.py" "$trace" --json "$trace.attribution.json" || status=1
  gzip -f -1 "$trace"
fi
if [ "$profile" -eq 1 ] || [ "${RENDERS:-}" = 1 ]; then
  cat "$work/bench.log"
else
  # A failed build's log ends on stack frames (a Babel error ends on gensync frames, 2026-11-26), so its cause line,
  # the bench's "FAILED:" line, goes first.
  [ "$status" -ne 0 ] && grep -m1 -F 'replay-under-load: FAILED:' "$work/bench.log" | cut -c1-600 >&2
  grep -v -F '[BABEL] Note:' "$work/bench.log" | tail -3
fi
python3 -I - "$work" "$out" "$n" "$stressors" "$load1" "$status" "$(git rev-parse HEAD)" "$(hostname -s)" \
  "${REPLAY_UNDER_LOAD_PINNED:+pinned}" "$load_tool" "$load_qos" <<'PY'
import datetime, json, os, sys
work, out, n, stressors, load1, status, commit, host, pinned, load_tool, load_qos = sys.argv[1:12]
n, stressors, load1 = int(n), int(stressors), float(load1)
try:
    bench = json.load(open(os.path.join(work, "bench.json")))
except (OSError, ValueError):
    # Babel's "deoptimised the styling" notes print on every build of the 500 KB App.tsx, so a failed run's tail was
    # those notes and the sensor's head_error never reached its cause (2026-11-27, head 4d193af): drop them first.
    log = "\n".join(l for l in open(os.path.join(work, "bench.log"), errors="replace").read().splitlines()
                    if not l.startswith("[BABEL] Note:"))
    # The cause first: the bench's FAILED line (or the first line naming an error), then the log's tail.
    lines = [line.strip() for line in log.splitlines() if line.strip()]
    cause = next((l for l in lines if l.startswith("replay-under-load: FAILED:")), "") or next(
        (l for l in lines if "Error" in l and not l.startswith("at ")), "")
    tail = log[-500:]
    bench = {"error": ((cause[:400] + " ... " + tail) if cause and cause not in tail else log[-800:]) or "no bench output"}
try:
    samples = [int(x) for x in open(os.path.join(work, "runnable")).read().split()]
except (OSError, ValueError):
    samples = []
# On the whole machine the load average is the reading; on a --cores slice, the run's runnable threads over its CPUs.
per_core = (sum(samples) / len(samples) / n) if (pinned and samples) else load1 / n
doc = {**bench, "schema": "perf-vm-replay/v1", "bench_schema": bench.get("schema"), "host": host, "commit": commit,
       "cores": n, "stressors": stressors, "load_tool": load_tool, "load_qos": load_qos, "load_1m": load1, "load_per_core": round(per_core, 2),
       "load_basis": "runnable threads on the run's CPUs" if pinned else "/proc/loadavg over nproc",
       # The whole host's load over all its CPUs: load_per_core counts only threads pinned to the run's CPU list, so
       # a neighbor allowed on every CPU (an agent's build) shares the run's CPUs uncounted. A 16-core host at load 90
       # read load_per_core 4.36 while the renderer waited for a CPU 18x its own CPU time (2026-11-28, cpu_wait_x).
       "host_load_per_core": round(load1 / (os.cpu_count() or n), 2),
       "at": bench.get("at") or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
if status != "0" and "error" not in doc:
    doc["error"] = "the bench exited nonzero"
json.dump(doc, open(out, "w"), indent=1)
print(json.dumps({k: doc.get(k) for k in ("frame_p95_ms", "renderer_main_busy_pct", "renderer_main_cpu_pct", "cpu_wait_x", "load_per_core",
                                       "host_load_per_core", "load_qos", "cores", "error")}))
PY
exit "$status"
