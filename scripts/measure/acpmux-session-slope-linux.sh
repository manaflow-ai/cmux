#!/usr/bin/env bash
# acpmux daemon cost as a function of live sessions (cmux-session-cost-constant p5). Leo, 2026-11-29: "we need to
# improve cmux" / "dont stop at the first pass \"fix\" we need to improve things". His Mac read acpmux at 47% CPU with
# about 25 live sessions.
#
#   cmux-ci test --worktree --setup rust -- bash scripts/measure/acpmux-session-slope-linux.sh [ns=1,5,25] [seconds=90]
#     [rate=1] [readers=4] [perf=1] [acpmux_bin=PATH] [claude=MS]
#
# For each N: `coord-sim drive --coordinators N` against its own release acpmux daemon (coord-sim's drive: scratch
# HOME, own socket), the daemon's own CPU read from /proc/PID/stat (not the reaped `acpmux send` children that
# run.json's daemon_cpu_s also counts), per-thread CPU by thread name at the end, and with perf=1 a `perf record -g`
# of the daemon whose top symbols are printed. Prints one `SLOPE {json}` line per N and `SLOPE-FIT {json}` (CPU-s per
# session and per event). claude=MS runs stand-in Claude sessions (coord-sim claude: one tool call with its
# PreToolUse/PostToolUse hook callbacks every MS) instead of the ACP stand-ins. Raw files go to $FAST_CHECKS_OUT/acpmux-slope when set.
set -uo pipefail
ns=1,5,25
seconds=90
rate=1
readers=4
perf=1
acpmux_bin=""
claude=0
for arg in "$@"; do
  case "$arg" in
    ns=*) ns="${arg#ns=}" ;;
    seconds=*) seconds="${arg#seconds=}" ;;
    rate=*) rate="${arg#rate=}" ;;
    readers=*) readers="${arg#readers=}" ;;
    perf=*) perf="${arg#perf=}" ;;
    acpmux_bin=*) acpmux_bin="${arg#acpmux_bin=}" ;;
    claude=*) claude="${arg#claude=}" ;;
    *) echo "acpmux-session-slope-linux.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
root="$(git rev-parse --show-toplevel 2>/dev/null || (cd "$(dirname "$0")/../.." && pwd))"
cd "$root"
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh
export PATH="$HOME/.cargo/bin:$PATH"
crate="$root/cmux-tui/crates/coord-sim"
if [[ -z "$acpmux_bin" ]]; then
  # Symbols for perf, same optimisation level.
  (cd "$root/cmux-tui" && CARGO_PROFILE_RELEASE_DEBUG=line-tables-only RUSTFLAGS="${RUSTFLAGS:-} -C force-frame-pointers=yes" cargo build --locked --release -p acpmux --bin acpmux 2>&1 | tail -n 3) || exit 1
fi
(cd "$crate" && cargo build --locked --release 2>&1 | tail -n 3) || exit 1
tui_target="$(cd "$root/cmux-tui" && cargo metadata --locked --no-deps --format-version 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
sim_target="$(cd "$crate" && cargo metadata --locked --no-deps --format-version 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
sim="$sim_target/release/coord-sim"
acpmux_exe="${acpmux_bin:-$tui_target/release/acpmux}"
work="$(mktemp -d /tmp/acpmux-slope.XXXXXX)"
chmod 700 "$work"
out="$work/out"
# Each run gets its own folder under the kept output: a second run in the same
# job must not read the last run's daemon.pid and sample a daemon that is gone.
if [[ -n "${FAST_CHECKS_OUT:-}" ]]; then
  mkdir -p "$FAST_CHECKS_OUT/acpmux-slope"
  out="$(mktemp -d "$FAST_CHECKS_OUT/acpmux-slope/run.XXXXXX")"
fi
mkdir -p "$out"
shape="$crate/shapes/leo-peak.json"
have_perf=0
perf_bin=""
if [[ "$perf" == 1 ]]; then
  command -v perf >/dev/null || sudo apt-get install -y -qq linux-tools-common "linux-tools-$(uname -r)" >/dev/null 2>&1 || true
  sudo sysctl -q kernel.perf_event_paranoid=-1 2>/dev/null || true
  # Ubuntu's /usr/bin/perf is a wrapper that fails when no linux-tools package matches the running (cloud) kernel;
  # any installed linux-tools perf binary records this kernel's events fine.
  perf_bin="$(command -v perf || true)"
  if [[ -z "$perf_bin" ]] || ! "$perf_bin" --version >/dev/null 2>&1; then
    sudo apt-get install -y -qq linux-tools-generic >/dev/null 2>&1 || true
    perf_bin="$(ls -1 /usr/lib/linux-tools-*/perf /usr/lib/linux-tools/*/perf 2>/dev/null | sort -V | tail -n 1)"
  fi
  [[ -n "$perf_bin" ]] && "$perf_bin" --version >/dev/null 2>&1 && have_perf=1
fi
echo "SLOPE-HOST nproc=$(nproc) commit=$(git rev-parse HEAD 2>/dev/null) perf=$have_perf perf_bin=${perf_bin:-} acpmux=$acpmux_exe"
hz="$(getconf CLK_TCK)"

cpu_of() { # utime+stime ticks of PID
  awk '{print $14+$15}' "/proc/$1/stat" 2>/dev/null || echo ""
}

IFS=, read -r -a nlist <<<"$ns"
for n in "${nlist[@]}"; do
  run="$out/n$n"
  mkdir -p "$run/chats"
  "$sim" gen --format script --shape "$shape" --seed 1 --coordinators "$n" --scale 1 --out "$run/chats" >"$run/gen.log" 2>&1
  "$sim" drive --coordinators "$n" --rate "$rate" --target acpmux --duration "$seconds" --drain 30 --seed 1 \
    --readers "$readers" --shape "$shape" --scripts "$run/chats" --acpmux "$acpmux_exe" --claude-tools-ms "$claude" --out "$run/drive" \
    >"$run/drive.log" 2>&1 &
  drive_pid=$!
  pid=""
  for _ in $(seq 1 600); do
    [[ -s "$run/drive/daemon.pid" ]] && pid="$(cat "$run/drive/daemon.pid")" && break
    kill -0 "$drive_pid" 2>/dev/null || break
    sleep 0.1
  done
  perf_pid=""
  start_ticks=""; last_ticks=""; start_ts="$(date +%s.%N)"
  if [[ -n "$pid" ]]; then
    start_ticks="$(cpu_of "$pid")"
    if [[ "$have_perf" == 1 ]]; then
      # Bounded by root's own timeout: a later `sudo kill -INT` of the sudo PID is not relayed to perf, so perf
      # was torn down by the job's process-group kill and left a perf.data with no finished header (0 samples).
      sudo -n timeout -s INT -k 30 "$((seconds > 10 ? seconds - 5 : seconds))" \
        "$perf_bin" record -e cpu-clock -F 499 -g -p "$pid" -o "$run/perf.data" >"$run/perf-record.log" 2>&1 &
      perf_pid=$!
    fi
    # Sample until the daemon exits; keep the last readable per-thread table. Halfway through, list the
    # daemon's inotify watches (fdinfo inode -> path under this run's folders): which folders its notify thread
    # is woken for.
    tick=0
    while kill -0 "$pid" 2>/dev/null; do
      tick=$((tick + 1))
      if [[ "$tick" == "$((seconds / 2))" ]]; then
        grep -h '^inotify' /proc/"$pid"/fdinfo/* 2>/dev/null | sed -E 's/.* ino:([0-9a-f]+) .* mask:([0-9a-f]+).*/\1 \2/' >"$run/inotify.raw" || true
        while read -r ino mask; do
          printf '%s\t%s\n' "$mask" "$(find "$work" /tmp -xdev -inum "$((16#$ino))" -print -quit 2>/dev/null)"
        done <"$run/inotify.raw" >"$run/inotify.tsv" 2>/dev/null || true
      fi
      t="$(cpu_of "$pid")"; [[ -n "$t" ]] && last_ticks="$t" && end_ts="$(date +%s.%N)"
      { for s in /proc/"$pid"/task/*/stat; do
          tid="${s%/stat}"; tid="${tid##*/}"
          printf '%s\t%s\n' "$(cat /proc/"$pid"/task/"$tid"/comm 2>/dev/null)" "$(awk '{print $14+$15}' "$s" 2>/dev/null)"
        done; } >"$run/threads.tmp" 2>/dev/null && mv "$run/threads.tmp" "$run/threads.tsv"
      ls /proc/"$pid"/task 2>/dev/null | wc -l >"$run/nthreads"
      sleep 1
    done
  fi
  wait "$drive_pid"; drc=$?
  [[ -n "$perf_pid" ]] && wait "$perf_pid" 2>/dev/null
  "$sim" report "$run/drive" >"$run/report.json" 2>"$run/report.log" || true
  python3 -I - "$n" "$run" "${start_ticks:-0}" "${last_ticks:-0}" "$hz" "$start_ts" "${end_ts:-$start_ts}" "$drc" <<'PY'
import json, os, sys, collections
n, run, t0, t1, hz, s0, s1, rc = sys.argv[1:]
cpu = (float(t1) - float(t0)) / float(hz)
wall = float(s1) - float(s0)
info = {}
try: info = json.load(open(os.path.join(run, "drive", "run.json")))
except Exception as e: info = {"error": str(e)}
events = 0
try:
    with open(os.path.join(run, "drive", "events.ndjson")) as f:
        for line in f: events += 1
except OSError: pass
threads = collections.Counter()
try:
    for line in open(os.path.join(run, "threads.tsv")):
        name, ticks = line.rstrip("\n").split("\t")
        # Group numbered workers (tokio-runtime-w, acpmux-xyz-3) by their name stem.
        stem = name.rstrip("0123456789-")
        threads[stem] += int(ticks or 0) / float(hz)
except OSError: pass
row = {"n": int(n), "daemon_cpu_s": round(cpu, 2), "wall_s": round(wall, 1), "mean_cpu_pct": round(100 * cpu / wall, 1) if wall else None,
       "events": events, "cpu_ms_per_event": round(1000 * cpu / events, 3) if events else None,
       "run_json_cpu_s": info.get("daemon_cpu_s"), "drained": info.get("drained"), "drive_rc": int(rc),
       "threads_top": {k: round(v, 2) for k, v in threads.most_common(8)}}
try: row["nthreads"] = int(open(os.path.join(run, "nthreads")).read())
except Exception: pass
try:
    watches = [l.rstrip("\n").split("\t", 1) for l in open(os.path.join(run, "inotify.tsv"))]
    parents = collections.Counter(os.path.dirname(p) or "?" for _, p in watches)
    row["inotify_watches"] = len(watches)
    row["inotify_top"] = dict(parents.most_common(6))
    row["inotify_sample"] = [p for _, p in watches[:8]]
except OSError: pass
print("SLOPE", json.dumps(row), flush=True)
json.dump(row, open(os.path.join(run, "slope.json"), "w"))
PY
  if [[ -s "$run/perf.data" ]]; then
    sudo -n "$perf_bin" report -i "$run/perf.data" --no-children --sort symbol --stdio --percent-limit 0.7 2>/dev/null \
      | grep -v '^#' | grep -v '^$' | grep -E '^ +[0-9]' | head -45 | sed "s/^/PERF n=$n /"
    # Inclusive time per acpmux function: fold each sample's stack ourselves (each function counted once per sample).
    # One pass over the samples, inlined frames not resolved (addr2line per frame took a 25-session profile past the
    # job's hour), bounded; both folds below read it.
    sudo -n timeout 900 "$perf_bin" script --no-inline -i "$run/perf.data" -F ip,sym >"$run/perf.txt" 2>/dev/null
    python3 -I -c '
import sys, collections, re
inc = collections.Counter(); total = 0; seen = set()
def flush():
    global total
    if seen:
        total += 1
        for f in seen: inc[f] += 1
        seen.clear()
for line in sys.stdin:
    line = line.strip()
    if not line: flush(); continue
    parts = line.split(None, 1)
    if len(parts) < 2: continue
    sym = re.sub(r"::h[0-9a-f]{16}$", "", re.sub(r"\+0x[0-9a-f]+$", "", parts[1]))
    if "acpmux" in sym or "coord" in sym: seen.add(sym[:150])
flush()
for f, c in inc.most_common(60): print("%5.1f%% %s" % (100.0 * c / max(total, 1), f))
' <"$run/perf.txt" | sed "s/^/PERF-INCL n=$n /"
    # Each sample charged to its nearest named acpmux function (leaf first), and the kernel/libc leaves by who calls
    # them: which acpmux code pays for the malloc, the path walks (__d_lookup_rcu) and the map drops.
    python3 -I -c '
import sys, collections, re
near = collections.Counter(); pair = collections.Counter(); total = 0; stack = []
name = re.compile(r"^<?(acpmux|cmux_[a-z_]+)::")
def flush():
    global total
    if not stack: return
    total += 1
    own = next((f for f in stack if name.match(f)), "(none)")
    near[own] += 1
    pair[(stack[0][:50], own)] += 1
    stack.clear()
for line in sys.stdin:
    line = line.strip()
    if not line: flush(); continue
    parts = line.split(None, 1)
    if len(parts) < 2: continue
    stack.append(re.sub(r"::h[0-9a-f]{16}$", "", re.sub(r"\+0x[0-9a-f]+$", "", parts[1]))[:150])
flush()
for f, c in near.most_common(40): print("NEAR %5.1f%% %s" % (100.0 * c / max(total, 1), f))
for (leaf, f), c in pair.most_common(40): print("LEAF %5.1f%% %s <- %s" % (100.0 * c / max(total, 1), leaf, f))
' <"$run/perf.txt" | sed "s/^/PERF-BY n=$n /"
    sudo -n chmod a+r "$run/perf.data" 2>/dev/null || true
  fi
  tail -n 5 "$run/drive.log" | sed "s/^/DRIVE n=$n /"
done
python3 -I - "$out" <<'PY'
import glob, json, os, sys
rows = sorted((json.load(open(p)) for p in glob.glob(os.path.join(sys.argv[1], "n*", "slope.json"))), key=lambda r: r["n"])
if len(rows) >= 2:
    a, b = rows[0], rows[-1]
    dn = b["n"] - a["n"]
    fit = {"from_n": a["n"], "to_n": b["n"],
           "cpu_pct_per_session": round((b["mean_cpu_pct"] - a["mean_cpu_pct"]) / dn, 3) if a["mean_cpu_pct"] is not None and b["mean_cpu_pct"] is not None else None,
           "cpu_ms_per_event": [r["cpu_ms_per_event"] for r in rows], "ns": [r["n"] for r in rows]}
    print("SLOPE-FIT", json.dumps(fit))
PY
