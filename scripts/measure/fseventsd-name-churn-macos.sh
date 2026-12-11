#!/usr/bin/env bash
# fseventsd memory against file-name churn on a Mac: does writing NEW file names (a temp dir's mktemp
# files, one per command) grow fseventsd's resident
# memory, beyond writing the same number of events to names it already knows? Run on a test Mac:
#   cmux-ci run --class exclusive --measurement --script scripts/measure/fseventsd-name-churn-macos.sh --ref SHA
#     [--arg MINUTES [--arg RATE [--arg STREAMS]]]
#   MINUTES  length of each phase (default 8)
#   RATE     file writes a minute in the busy phases (default 3000)
#   STREAMS  FSEvents streams on / held open, each drained, for the whole run (default 50: editors and
#            daemons that watch a home or a root)
#
# Phases, in order: idle (no writes), same (RATE writes a minute to 50 fixed names, rewritten in place), new
# (RATE writes a minute, each to a name never used before, kept until the end as a temp dir keeps them),
# idle-after. Per phase a line `FSNAMES {json}`: phase, minutes, writes, fseventsd_kb at start and end, and
# kb_per_hour (a least-squares slope over samples every 20 s). Everything is under one scratch root,
# removed on exit.
set -euo pipefail

minutes="${1:-8}"
rate="${2:-3000}"
streams="${3:-50}"
[[ "$minutes" =~ ^[1-9][0-9]?$ ]] || { echo "fseventsd-name-churn: MINUTES must be 1-99" >&2; exit 2; }
[[ "$rate" =~ ^[1-9][0-9]{0,5}$ ]] || { echo "fseventsd-name-churn: RATE must be 1-999999" >&2; exit 2; }
[[ "$streams" =~ ^[0-9]{1,4}$ ]] || { echo "fseventsd-name-churn: STREAMS must be 0-9999" >&2; exit 2; }
[ "$(uname -s)" = Darwin ] || { echo "fseventsd-name-churn: macOS only" >&2; exit 2; }

root="$(mktemp -d "${TMPDIR:-/tmp}/fsnames.XXXXXX")"
root="$(cd "$root" && pwd -P)"
watch_pid=""
cleanup() {
  set +e
  [ -n "$watch_pid" ] && kill "$watch_pid" 2>/dev/null && wait "$watch_pid" 2>/dev/null
  rm -rf "$root"
}
trap cleanup EXIT

cat >"$root/watch.py" <<'PY'
import ctypes, sys, signal
n = int(sys.argv[1])
cs = ctypes.CDLL('/System/Library/Frameworks/CoreServices.framework/CoreServices')
cf = ctypes.CDLL('/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation')
vp = ctypes.c_void_p
cf.CFStringCreateWithCString.restype = vp; cf.CFStringCreateWithCString.argtypes = [vp, ctypes.c_char_p, ctypes.c_uint32]
cf.CFArrayCreate.restype = vp; cf.CFArrayCreate.argtypes = [vp, ctypes.POINTER(vp), ctypes.c_long, vp]
cf.CFRunLoopGetCurrent.restype = vp
cf.CFRunLoopRunInMode.argtypes = [vp, ctypes.c_double, ctypes.c_bool]
mode = vp.in_dll(cf, 'kCFRunLoopDefaultMode')
CB = ctypes.CFUNCTYPE(None, vp, vp, ctypes.c_size_t, vp, ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_uint64))
seen = [0]
def cb(s, info, count, paths, flags, ids):
    seen[0] += count
ccb = CB(cb)
cs.FSEventStreamCreate.restype = vp
cs.FSEventStreamCreate.argtypes = [vp, CB, vp, vp, ctypes.c_uint64, ctypes.c_double, ctypes.c_uint32]
cs.FSEventStreamScheduleWithRunLoop.argtypes = [vp, vp, vp]
cs.FSEventStreamStart.argtypes = [vp]
path = cf.CFStringCreateWithCString(None, b'/', 0x08000100)
arr = cf.CFArrayCreate(None, (vp * 1)(path), 1, None)
loop = cf.CFRunLoopGetCurrent()
for _ in range(n):
    st = cs.FSEventStreamCreate(None, ccb, None, arr, 0xFFFFFFFFFFFFFFFF, 0.5, 0x10)  # FileEvents
    cs.FSEventStreamScheduleWithRunLoop(st, loop, mode); cs.FSEventStreamStart(st)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
while True:
    cf.CFRunLoopRunInMode(mode, 5.0, False)
PY

cat >"$root/phase.py" <<'PY'
import json, os, subprocess, sys, time
phase, minutes, rate, root = sys.argv[1], float(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
pid = subprocess.run(['pgrep', '-x', 'fseventsd'], capture_output=True, text=True).stdout.split()[0]
def kb():
    out = subprocess.run(['ps', '-o', 'rss=', '-p', pid], capture_output=True, text=True).stdout.strip()
    return int(out or 0)
d = os.path.join(root, phase); os.makedirs(d, exist_ok=True)
end = time.monotonic() + minutes * 60
gap = 60.0 / rate if phase in ('same', 'new') else None
samples, writes, nxt, tick = [], 0, time.monotonic(), time.monotonic()
start_kb = kb()
while time.monotonic() < end:
    now = time.monotonic()
    if now >= tick:
        samples.append((now, kb())); tick = now + 20
    if gap is None:
        time.sleep(min(1.0, max(0.0, tick - now))); continue
    if now < nxt:
        time.sleep(min(nxt - now, 0.05)); continue
    name = os.path.join(d, 'f%02d' % (writes % 50)) if phase == 'same' else os.path.join(d, 'warm-call-%08d' % writes)
    with open(name, 'w') as f:
        f.write('x' * 64)
    writes += 1; nxt += gap
samples.append((time.monotonic(), kb()))
t0 = samples[0][0]
xs = [(t - t0) / 3600 for t, _ in samples]; ys = [k for _, k in samples]
mx, my = sum(xs) / len(xs), sum(ys) / len(ys)
den = sum((x - mx) ** 2 for x in xs) or 1
slope = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / den
print('FSNAMES ' + json.dumps({'phase': phase, 'minutes': minutes, 'writes': writes, 'fseventsd_kb_start': start_kb,
                              'fseventsd_kb_end': ys[-1], 'kb_per_hour': round(slope), 'samples': len(samples)}),
      flush=True)
PY

python3 "$root/watch.py" "$streams" &
watch_pid=$!
sleep 10
echo "FSNAMES-START {\"macos\": \"$(sw_vers -productVersion)\", \"streams\": $streams, \"rate\": $rate, \"minutes\": $minutes}"
for phase in idle same new idle-after; do
  python3 "$root/phase.py" "$phase" "$minutes" "$rate" "$root"
done
