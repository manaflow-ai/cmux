#!/usr/bin/env bash
# Same-host A/B of `_acpmux/status` under a storm of askers (cmux#68908). On Leo's Mac (2026-11-29) one app pane
# asked status 548 times in 10 min, each on a new connection, each a ~650 ms build: 358 s of daemon time per 10 min.
# Builds a release acpmux at HEAD (A) and with PATCH applied (B), starts each in a scratch HOME/ACPMUX_HOME/socket,
# and has CALLERS loops each open a new connection, initialize, ask `_acpmux/status`, close, for SECONDS. Alternates
# A B / B A per round on this one host. Reads the daemon's own CPU from /proc/PID/stat and, where the build has it,
# `statusShare.builds` from the last answer.
#
# usage: acpmux-status-storm-ab.sh patch=PATH [rounds=3] [callers=8] [seconds=30]
# A patch that reverts the share measures what it saves: B is "without it".
# Prints STORM {json} per run and STORM-SUMMARY {json}.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"; cd "$root"
patch=""; rounds=3; callers=8; seconds=30
for arg in "$@"; do case "$arg" in
  patch=*) patch="${arg#patch=}" ;; rounds=*) rounds="${arg#rounds=}" ;;
  callers=*) callers="${arg#callers=}" ;; seconds=*) seconds="${arg#seconds=}" ;;
  *) echo "STORM: unknown arg $arg" >&2; exit 2 ;;
esac; done
[ -f "$patch" ] || { echo "STORM: patch=PATH needed" >&2; exit 2; }
export PATH="$HOME/.cargo/bin:$PATH"
out="$(mktemp -d /tmp/acpmux-storm.XXXXXX)"
target="${STORM_TARGET_DIR:-$out/target}"
build() { # full log kept; a failure prints its errors, not just the last lines
  (cd cmux-tui && CARGO_TARGET_DIR="$target" cargo build --locked --release -p acpmux --bin acpmux) >"$out/build.log" 2>&1 \
    || { grep -E -A12 "^error" "$out/build.log" | head -n 80 >&2; tail -n 5 "$out/build.log" >&2; return 1; }
}
build; cp "$target/release/acpmux" "$out/acpmux-A"
git apply "$patch"
trap 'git apply -R "$patch" 2>/dev/null || true' EXIT
build; cp "$target/release/acpmux" "$out/acpmux-B"
git apply -R "$patch"; trap - EXIT

run_one() { # variant round
  local v="$1" r="$2" d; d="$(mktemp -d "$out/run-$v-$r.XXXX")"
  mkdir -p "$d/home" "$d/ah"
  local sock; sock="$(mktemp -u /tmp/stm.XXXXXX.sock)"
  local env=(env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$d/home" TMPDIR=/tmp ACPMUX_HOME="$d/ah" ACPMUX_SOCKET="$sock"
    ACPMUX_LOGIN_ENV=0 ACPMUX_SPARE_HARNESS=0 ACPMUX_SESSION_CPU_CLASS=normal)
  "${env[@]}" "$out/acpmux-$v" daemon run --log warn >"$d/daemon.out" 2>"$d/daemon.err" &
  local pid=$!
  for _ in $(seq 1 200); do [ -S "$sock" ] && break; sleep 0.05; done
  python3 -I - "$sock" "$pid" "$callers" "$seconds" "$v" "$r" <<'PY' || true
import json, socket, sys, threading, time, statistics
sock, pid, callers, seconds, v, r = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), float(sys.argv[4]), sys.argv[5], sys.argv[6]
def cpu():
    f = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
    return (int(f[11]) + int(f[12])) / 100.0  # utime+stime, CLK_TCK 100
def ask():
    s = socket.socket(socket.AF_UNIX); s.settimeout(30); s.connect(sock)
    f = s.makefile("rwb")
    def call(i, m, p):
        f.write((json.dumps({"jsonrpc": "2.0", "id": i, "method": m, "params": p}) + "\n").encode()); f.flush()
        while True:
            msg = json.loads(f.readline())
            if msg.get("id") == i: return msg
    call(1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": "status-storm", "version": "0"}})
    t = time.monotonic(); res = call(2, "_acpmux/status", {}); dt = time.monotonic() - t
    s.close(); return dt, res.get("result") or {}
ask()  # warm: the first build is not the storm's
lat, last, errs = [], [{}], [0]
c0, t0 = cpu(), time.monotonic(); stop = t0 + seconds
def loop():
    while time.monotonic() < stop:
        try:
            dt, res = ask(); lat.append(dt); last[0] = res
        except Exception:
            errs[0] += 1
ts = [threading.Thread(target=loop) for _ in range(callers)]
[t.start() for t in ts]; [t.join() for t in ts]
wall, c = time.monotonic() - t0, cpu() - c0
share = last[0].get("statusShare") or {}
print("STORM " + json.dumps({"variant": v, "round": int(r), "callers": callers, "asks": len(lat), "errors": errs[0],
    "wall_s": round(wall, 1), "daemon_cpu_s": round(c, 2), "cpu_ms_per_ask": round(1000 * c / max(len(lat), 1), 2),
    "p50_ms": round(1000 * statistics.median(lat), 1) if lat else None,
    "p99_ms": round(1000 * sorted(lat)[int(0.99 * (len(lat) - 1))], 1) if lat else None,
    "builds": share.get("builds"), "shared": share.get("shared"), "last_build_us": share.get("lastBuildUs")}), flush=True)
PY
  kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; rm -f "$sock"
}

: >"$out/rows.ndjson"
for r in $(seq 1 "$rounds"); do
  if (( r % 2 )); then order="A B"; else order="B A"; fi
  for v in $order; do run_one "$v" "$r" | tee -a "$out/rows.ndjson"; done
done
python3 -I - "$out/rows.ndjson" <<'PY'
import json, sys, statistics
rows = [json.loads(l.split(" ", 1)[1]) for l in open(sys.argv[1]) if l.startswith("STORM ")]
s = {}
for v in "AB":
    rs = [x for x in rows if x["variant"] == v]
    if not rs: continue
    s[v] = {k: round(statistics.mean(x[k] for x in rs if x[k] is not None), 2)
            for k in ("asks", "daemon_cpu_s", "cpu_ms_per_ask", "p50_ms", "p99_ms") if any(x[k] is not None for x in rs)}
    b = [x["builds"] for x in rs if x["builds"] is not None]
    if b: s[v]["builds"] = round(statistics.mean(b), 1)
print("STORM-SUMMARY " + json.dumps(s), flush=True)
PY
