#!/usr/bin/env bash
# Run scripts/cmux-next/hidden-tab-freeze-live.py on a fleet capture slot against a fleet DEV build, with in-tree
# pages off or on.
#
#   scripts/cmux-next/hidden-tab-freeze-slot.sh JOB off|on OUT_DIR [-- hidden-tab-freeze-live args...]
#
# JOB is a done `cmux-ci build cmux` job. The build is staged once per host under
# /Users/Shared/cmux-capture/hidden-tab-freeze/<JOB>, launched in a shared capture slot with `capture-host launch`
# (no focus taken: the app never activates), and the live script runs on the host against the slot's socket. `on`
# sets the `browser.inTreePages` tunable through the socket, quits the app and relaunches it (the mode is read once
# at launch); `off` runs the build's own default (off for a tag that does not start with in-tree-pages) and the live
# script checks the mode either way. The app quits through its quit action at the end and the lease is released,
# which stops every process of the slot. A lease lasts at most 10 minutes; one mode takes about 4.
# CAPTURE_HOST_EXCLUDE: hosts acquire never tries (space-separated).
set -euo pipefail
job=${1:?usage: hidden-tab-freeze-slot.sh JOB off|on OUT_DIR [-- args]}
mode=${2:?usage: hidden-tab-freeze-slot.sh JOB off|on OUT_DIR [-- args]}
out=${3:?usage: hidden-tab-freeze-slot.sh JOB off|on OUT_DIR [-- args]}
shift 3
[ "${1:-}" = "--" ] && shift
[[ $job =~ ^[A-Za-z0-9._-]+$ ]] || { echo "bad JOB: $job" >&2; exit 2; }
case "$mode" in off|on) ;; *) echo "mode must be off or on" >&2; exit 2 ;; esac
args=
[ $# -eq 0 ] || args=$(printf '%q ' "$@")
here=$(cd "$(dirname "$0")" && pwd)
. "$here/capture-host-env.sh"
mkdir -p "$out"
stage=/Users/Shared/cmux-capture/hidden-tab-freeze/$job
run=$stage/run-$mode-$(date +%H%M%S)
excludes=()
for h in ${CAPTURE_HOST_EXCLUDE:-}; do excludes+=(--exclude "$h"); done
export CAPTURE_HOST_ACQUIRE_TIMEOUT_SECONDS="${CAPTURE_HOST_ACQUIRE_TIMEOUT_SECONDS:-900}"
capture-host acquire --slot ${excludes[@]+"${excludes[@]}"} >"$out/lease.txt" 2>"$out/lease.err" &
lease_pid=$!
release() {
  if [ -n "${host:-}" ]; then ssh -o BatchMode=yes "$host" "rm -rf '$run'" >/dev/null 2>&1 || true; fi
  kill "$lease_pid" 2>/dev/null || true
  for _ in $(seq 1 50); do kill -0 "$lease_pid" 2>/dev/null || break; sleep 0.2; done  # sleep-ok: acquire's own exit after the stop
  [ -n "${lease:-}" ] || lease=$(grep -o 'slot-[A-Za-z0-9._-]*' "$out/lease.txt" 2>/dev/null | head -1 || true)
  if [ -n "${lease:-}" ]; then capture-host release "$lease" >/dev/null 2>&1 || true; fi
}
trap release EXIT
lease=
while :; do  # until acquire prints a lease or exits (it bounds itself)
  lease=$(grep -o 'slot-[A-Za-z0-9._-]*' "$out/lease.txt" 2>/dev/null | head -1 || true)
  [ -n "$lease" ] && capture-host slot-info "$lease" >/dev/null 2>&1 && break
  if ! kill -0 "$lease_pid" 2>/dev/null; then
    lease=$(grep -o 'slot-[A-Za-z0-9._-]*' "$out/lease.txt" 2>/dev/null | head -1 || true)
    [ -n "$lease" ] && break
    echo "no capture slot: $(tail -3 "$out/lease.err" 2>/dev/null)" >&2
    exit 1
  fi
  sleep 2  # sleep-ok: the poll tick while acquire waits for a slot
done
acquired=$(date +%s)
info=$(capture-host slot-info "$lease")
host=$(sed -n 's/.*host=\([^ ]*\).*/\1/p' < <(printf '%s\n' "$info"))
slot=$(sed -n 's/.*slot=\([^ ]*\).*/\1/p' < <(printf '%s\n' "$info"))
echo "lease $lease host $host slot $slot mode $mode" | tee "$out/slot.txt"

commit=${HTF_COMMIT:-$(cmux-ci status "$job" 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("ref", ""))' 2>/dev/null || true)}
[[ $commit =~ ^[0-9a-f]{40}$ ]] || { echo "no 40-hex commit for job $job (set HTF_COMMIT)" >&2; exit 2; }
ssh -o BatchMode=yes "$host" "export PATH=\$HOME/.local/bin:\$PATH; set -e; mkdir -p '$stage' '$run'
  if ! find '$stage' -maxdepth 1 -name '*.app' | grep -q .; then
    tmp=\$(mktemp -d '$stage/unzip.XXXXXX') && cmux-ci artifact '$job' \"\$tmp/app.zip\" >/dev/null && ditto -x -k \"\$tmp/app.zip\" \"\$tmp\" &&
    for a in \"\$tmp\"/*.app; do [ -e '$stage'/\"\$(basename \"\$a\")\" ] || mv \"\$a\" '$stage/'; done; rm -rf \"\$tmp\"
  fi
  echo '$commit' > '$stage/capture-commit'"
scp -q "$here/hidden-tab-freeze-live.py" "$here/hidden-video-thaw-live.webm" "$host:$run/"
app=$(ssh -o BatchMode=yes "$host" "ls -d '$stage'/*.app | head -1")
[ -n "$app" ] || { echo "job $job staged no app" >&2; exit 1; }
# The commit the bundle names wins (a working-tree build names its own, not the job's base).
named=$(ssh -o BatchMode=yes "$host" "python3 -I -c 'import plistlib,sys; p=plistlib.load(open(sys.argv[1]+\"/Contents/Info.plist\",\"rb\")); print(p.get(\"CMUXCommit\") or p.get(\"CMUXGitSHA\") or \"\")' '$app'" 2>/dev/null || true)
if [[ $named =~ ^[0-9a-f]{7,40}$ ]] && [ "$named" != "$commit" ]; then
  echo "bundle names commit $named (job ref $commit)"
  commit=$named
  ssh -o BatchMode=yes "$host" "echo '$commit' > '$stage/capture-commit'"
fi
capture-host launch --commit "$commit" "$lease" "$app" htf -- | tee "$out/launch.txt"
# rpc METHOD JSON_PARAMS: one call on the slot's socket, the start of its reply printed.
rpc() {
  ssh -o BatchMode=yes "$host" "python3 -I -c 'import json,socket,sys; s=socket.socket(socket.AF_UNIX); s.settimeout(30); s.connect(sys.argv[1]); s.sendall((json.dumps({\"id\":1,\"method\":sys.argv[2],\"params\":json.loads(sys.argv[3])})+chr(10)).encode()); print(s.recv(65536)[:400].decode(errors=\"replace\"))' '$sock' '$1' '$2'"
}
sock=$(grep -o 'socket=[^ ]*' "$out/launch.txt" | tail -1 | cut -d= -f2-)
pid=$(grep -o 'pid=[0-9]*' "$out/launch.txt" | tail -1 | cut -d= -f2)
[ -n "$sock" ] && [ "$sock" != none ] && [ -n "$pid" ] || { echo "the app never opened its control socket" >&2; exit 1; }
if [ "$mode" = on ]; then
  rpc debug.tunables '{"action":"set","key":"browser.inTreePages","value":true}' | tee "$out/tunable.txt"
  rpc action.run '{"action":"quitKeepSessions"}' | tee -a "$out/tunable.txt" || true
  CAPTURE_HOST_RELAUNCH_EXIT_SECONDS=60 capture-host relaunch "$lease" -- | tee "$out/relaunch.txt"
  sock=$(grep -o 'socket=[^ ]*' "$out/relaunch.txt" | tail -1 | cut -d= -f2-)
  pid=$(grep -o 'pid=[0-9]*' "$out/relaunch.txt" | tail -1 | cut -d= -f2)
  [ -n "$sock" ] && [ "$sock" != none ] && [ -n "$pid" ] || { echo "the relaunched app never opened its control socket" >&2; exit 1; }
fi

set +e
left=$((600 - ($(date +%s) - acquired) - 40))
[ "$left" -gt 200 ] || { echo "only ${left}s left on the lease; not starting the run" >&2; exit 1; }
ssh -o BatchMode=yes "$host" "cd '$run' && python3 -I hidden-tab-freeze-live.py --socket '$sock' --pid '$pid' --out '$run/out' \
  --in-tree $mode --shots --label '$job-$mode' $args" 2>&1 | tee "$out/run.txt"
status=${PIPESTATUS[0]}
set -e
scp -q -r "$host:$run/out/." "$out/" || true
rpc action.run '{"action":"quitKeepSessions"}' >/dev/null 2>&1 || true
echo "results in $out (exit $status)"
exit "$status"
