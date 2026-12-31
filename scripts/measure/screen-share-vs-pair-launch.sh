#!/usr/bin/env bash
# The two-half screen-share-vs-pair.sh run (peer-token=) as one command, from a lane VM or any host with cmux-ci.
#
#   scripts/measure/screen-share-vs-pair-launch.sh HOST_MAC VIEWER_MAC [--ref SHA] [--viewer-ip IP] [--host-label L] [--viewer-label L] [--queue-anyway] [--shared-console] [RUN_ARG...]
#   (--host-label bench for a bench-only worker such as the dedicated bench mini; repeatable;
#   --viewer-label does the same for the viewer half, e.g. a Mac whose runner serves only a label such as nightly)
#   --shared-console reserves each Mac's console session and allows other work that fits. It requires a reviewed --ref.
#   e.g. scripts/measure/screen-share-vs-pair-launch.sh cmux19 cmux23 host=nightly inputs=key,click,scroll samples=30 trials=2
#
# By hand the pair is three cmux-ci runs: a mode=probe step on the viewer to learn its LAN address (the host half
# needs partner-ip= and nothing on a lane VM knows a mini's office address), then the host and viewer halves with
# the same --pair key and peer-token, each pinned. This makes the token and key, reads the viewer's address from
# its probe (unless --viewer-ip), starts both halves at once and waits for both. RUN_ARGs go to the host half
# (mode=run, partner= and partner-ip= are set here). Logs and report.tgz land in $OUT (default
# artifacts/screen-share-vs-pair-launch/<key>/): host.log, viewer.log, probe.log.
# The controller runs an unlisted scripts/measure script only at a commit on feat-cmux-next or main, so --ref
# defaults to this checkout's merge-base with origin/feat-cmux-next (a PR head is refused with HTTP 400).
# Exit: the host half's exit (0 measured, 1 failed, 3 unreachable), 2 bad arguments, 4 no viewer address,
# 5 a half was refused at submit (a refused viewer means the host is never sent; a refused host cancels the viewer), 6 a Mac is offline, paused or reserved,
# 7 the worker list could not be read (a slow or unreachable controller, not a missing Mac: retry)
# (--queue-anyway queues behind a pause or offline Mac instead, never someone else's reservation (a lease you hold passes); each half is pinned strictly, so it waits for that Mac and never moves).
# Whenever the launcher exits, it cancels any of its steps still queued or running, so no half outlives it.
set -uo pipefail
[[ $# -ge 2 ]] || { sed -n '3,4p' "$0" >&2; exit 2; }
host_mac=$1 viewer_mac=$2; shift 2
# The same name check as screen-share-vs-pair.sh partner=, so a name either half would refuse fails here in seconds,
# not after hours in the queue.
name_re='^[A-Za-z0-9][A-Za-z0-9.-]*$'
[[ "$host_mac" =~ $name_re && "$viewer_mac" =~ $name_re && "$host_mac" != "$viewer_mac" ]] \
  || { echo "HOST_MAC and VIEWER_MAC are two different fleet Mac names" >&2; exit 2; }
ref="" viewer_ip="" run_args=() host_labels=() viewer_labels=() queue_anyway= shared_console=
while [[ $# -gt 0 ]]; do
  case "$1" in
    --ref) ref=${2:-}; shift 2 ;;
    --viewer-ip) viewer_ip=${2:-}; shift 2 ;;
    --host-label) host_labels+=(--label "${2:-}"); shift 2 ;;
    --viewer-label) viewer_labels+=(--label "${2:-}"); shift 2 ;;
    --queue-anyway) queue_anyway=1; shift ;;
    --shared-console) shared_console=1; shift ;;
    mode=*|partner=*|partner-ip=*|peer-token=*|role=*) echo "$1 is set by this launcher" >&2; exit 2 ;;
    *=*) run_args+=("--arg=$1"); shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
# Refused here too, before any half is queued: the host half would exit 2 on it (screen-share-vs-pair.sh).
[[ " ${run_args[*]-} " == *" --arg=host=nightly "* && " ${run_args[*]-} " == *" --arg=source=synthetic "* ]] \
  && { echo "host=nightly needs source=screen (the NIGHTLY's helper has no synthetic source; host=commit runs synthetic)" >&2; exit 2; }
cd "$(git rev-parse --show-toplevel)"
ref=${ref:-$(git merge-base HEAD origin/feat-cmux-next 2>/dev/null || git merge-base HEAD origin/main)}
key="ssvp-$(date -u +%m%d%H%M)-$(openssl rand -hex 3)"
token=$(openssl rand -hex 32)
out=${OUT:-artifacts/screen-share-vs-pair-launch/$key}
mkdir -p "$out"
script=scripts/measure/screen-share-vs-pair.sh
route=(--class exclusive --measurement --label measure)
if [[ -n "$shared_console" ]]; then
  route=(--class light --os macos)
fi
common=("${route[@]}" --script "$script" --ref "$ref")

# A strictly pinned step on a paused Mac (disk, runner_job, host_lock) or a reserved one sits in the queue until the
# Mac frees up, hours at a time: the probe on a disk-paused viewer waited 140 min before the outer timeout. Ask first.
# --queue-anyway still refuses a reserved Mac: a fleet lease holds it for its owner's whole run, and a strictly pinned
# half behind it never starts (2026-11-29: the probe sat 2 h on cmux17 under another lane's lease, printing only
# "still queued"). A paused Mac frees up when its runner job ends; a reservation does not, so only pauses queue.
for mac in "$host_mac" "$viewer_mac"; do
  table=$(cmux-ci workers --name "$mac" --table 2>&1); rc=$?
  line=$(awk -v m="$mac" '$1 == m' < <(printf '%s\n' "$table") | head -1)
  why=""
  # A slow controller is not a missing Mac: say so, so the caller retries instead of picking another Mac.
  (( rc == 0 )) || { echo "launch: could not read the worker list for $mac (cmux-ci workers exit $rc): $(tail -1 < <(printf '%s\n' "$table")); retry, raise CMUX_CI_READ_TIMEOUT, or pass --queue-anyway" >&2; exit 7; }
  # The reservation is read from the worker JSON: the --table form prints no RESERVED line on every route (a lane VM's
  # cmux-ci printed none for cmux17 while its lease held it), so a grep of the table passed a reserved Mac.
  # A worker's reservation outlives its lease by a heartbeat or more: a lease released and re-granted to you still
  # showed the old holder (2026-11-29 07:45Z, rc=6 with both Macs leased). The lease list is the truth: a reservation
  # whose lease id is no longer listed is stale and passes.
  leases=$(cmux-ci lease list 2>/dev/null)
  reserved=$(cmux-ci workers --name "$mac" 2>/dev/null | LEASES="$leases" python3 -c '
import json, os, socket, sys, time
# A lease this caller holds is its own pin (the controller takes pins from the lease owner account): pass it.
mine = {"node:" + socket.gethostname().split(".")[0], os.environ.get("CMUX_CI_ACCOUNT", "")} - {"", "node:"}
try: o = json.load(sys.stdin)
except ValueError: sys.exit()
w = o.get(sys.argv[1]) if isinstance(o, dict) else None
r = (w or {}).get("reservation") or {}
held = r.get("state") == "reserved" and (r.get("until") or 0) > time.time()
import re
lid = re.search(r"lease-[A-Za-z0-9-]+", r.get("purpose") or "")
# Only a live row names its lease in brackets ("[lease-...]"); the list also prints ended leases bare ("lease lease-...
# of cmux17 ended ..."), so a bare substring match kept a swept lease live (2026-11-29 09:20Z, rc=6 on a Mac you hold).
if held and lid and os.environ.get("LEASES") and "[%s]" % lid.group(0) not in os.environ["LEASES"]:
    print("mine")  # its row still reads state=reserved: let the state check pass it too
    sys.exit()
if held and r.get("owner") in mine:
    print("mine")
elif held:
    print("reserved by %s until %s: %s" % (r.get("owner"), time.strftime("%H:%MZ", time.gmtime(r["until"])), (r.get("purpose") or "")[:160]))
' "$mac")
  # Your own lease shows the Mac as state=reserved in the table: that is the Mac you hold, so it counts as online.
  own=""; [[ "$reserved" == mine ]] && { own=1; reserved=""; }
  [[ -n "$reserved" ]] && { echo "launch: $mac is $reserved; pick another Mac (--queue-anyway never waits out a reservation)" >&2; exit 6; }
  [[ -n "$queue_anyway" ]] && continue
  [[ -n "$line" ]] || why="not in the worker list"
  [[ -z "$why" && "$line" != *" state=online "* && ! ( -n "$own" && "$line" == *" state=reserved "* ) ]] && why="offline (${line%%  healthy=*})"
  [[ -z "$why" && "$line" != *" paused=- "* ]] && why="claims paused: $(grep -oE 'paused=[^ ]+' < <(printf '%s\n' "$line"))"
  [[ -z "$why" ]] || { echo "launch: $mac is $why; pick another Mac or pass --queue-anyway" >&2; exit 6; }
done

# Cancel what this launcher queued when it exits: a half whose partner never arrives otherwise holds its Mac for the
# 30 min pair wait (the viewer, when the host half is refused at submit) and a probe can wait on a paused Mac for hours.
cancel_live_steps() {
  local f id
  for f in "$out/probe.log" "$out/viewer.log" "$out/host.log"; do
    [[ -f "$f" ]] || continue
    # A finished step refuses the cancel; that refusal is the expected answer and is dropped.
    id=$(grep -oE '^cmux-ci: step [0-9a-f]{24}' "$f" | head -1 | awk '{print $3}')
    [[ -n "$id" ]] && cmux-ci cancel "$id" --reason "screen-share-vs-pair-launch $key exited" >/dev/null 2>&1
  done
}
trap cancel_live_steps EXIT
trap 'exit 143' TERM INT  # an outer timeout's TERM still runs the EXIT trap; each cmux-ci runs under `wait` for that

if [[ -z "$viewer_ip" ]]; then
  echo "launch: probing $viewer_mac for its LAN address" >&2
  # partner= is the host: the probe's ssh leg fails (fleet Macs hold no keys for each other); only its self line counts.
  cmux-ci run "${common[@]}" ${viewer_labels[@]+"${viewer_labels[@]}"} --target-worker "$viewer_mac" --pin-strict --timeout 900 \
    --arg=mode=probe "--arg=partner=$host_mac" >"$out/probe.log" 2>&1 &
  wait $!
  viewer_ip=$(grep -oE "SSVP self [^ ]+ ip=[0-9.]+" "$out/probe.log" | head -1 | sed 's/.*ip=//')
fi
[[ "$viewer_ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] \
  || { echo "launch: no LAN address for $viewer_mac (see $out/probe.log)" >&2; tail -20 "$out/probe.log" >&2; exit 4; }
echo "launch: pair $key: host $host_mac -> viewer $viewer_mac $viewer_ip at $ref" >&2

cmux-ci run "${common[@]}" ${viewer_labels[@]+"${viewer_labels[@]}"} --pair "$key" --target-worker "$viewer_mac" --pin-strict --timeout 7200 \
  --arg=role=viewer "--arg=peer-token=$token" --artifact artifacts/screen-share-vs-pair/report.tgz \
  >"$out/viewer.log" 2>&1 &
viewer_pid=$!
# The controller refuses a pinned half at submit (a fleet reservation, a label the worker needs) while the other
# half sits in the pair wait for 30 min. Submit the host only once the viewer's step is accepted.
for _ in $(seq 120); do
  grep -q '^cmux-ci: step ' "$out/viewer.log" 2>/dev/null && break
  kill -0 "$viewer_pid" 2>/dev/null || break
  sleep 1
done
if ! grep -q '^cmux-ci: step ' "$out/viewer.log" 2>/dev/null; then
  wait "$viewer_pid" 2>/dev/null; viewer_rc=$?
  echo "launch: $key viewer half on $viewer_mac was not accepted (exit $viewer_rc); host not submitted:" >&2
  tail -5 "$out/viewer.log" >&2
  exit 5
fi
cmux-ci run "${common[@]}" ${host_labels[@]+"${host_labels[@]}"} --pair "$key" --target-worker "$host_mac" --pin-strict --timeout 7200 \
  --arg=mode=run "--arg=partner=$viewer_mac" "--arg=partner-ip=$viewer_ip" "--arg=peer-token=$token" \
  ${run_args[@]+"${run_args[@]}"} --artifact artifacts/screen-share-vs-pair/report.tgz >"$out/host.log" 2>&1 &
host_pid=$!
viewer_done_flag=0 viewer_rc=0 host_rc=0
# Watch both halves together: if the viewer exits non-zero (e.g. 600 s first-contact timeout or setup failure)
# while the host is still queued or dialing, cancel the host immediately instead of letting it claim or hold
# an exclusive Mac dialing a dead viewer.
while kill -0 "$host_pid" 2>/dev/null; do
  if [[ "$viewer_done_flag" == 0 ]] && ! kill -0 "$viewer_pid" 2>/dev/null; then
    wait "$viewer_pid"; viewer_rc=$?
    viewer_done_flag=1
    if [[ "$viewer_rc" != 0 ]]; then
      echo "launch: $key viewer half exited $viewer_rc while host still running; cancelling host half" >&2
      cancel_live_steps
      kill "$host_pid" 2>/dev/null || true
      break
    fi
  fi
  sleep 1
done
wait "$host_pid"; host_rc=$?
if [[ "$viewer_done_flag" == 0 ]]; then
  # Give the viewer a short grace period to observe /done and pack its artifact, then cancel if still alive.
  for _ in $(seq 1 15); do
    kill -0 "$viewer_pid" 2>/dev/null || break
    sleep 1
  done
  if kill -0 "$viewer_pid" 2>/dev/null; then
    cancel_live_steps
    kill "$viewer_pid" 2>/dev/null || true
  fi
  wait "$viewer_pid"; viewer_rc=$?
fi
if [[ "$viewer_done_flag" == 1 && "$viewer_rc" != 0 && "$host_rc" != 0 ]]; then
  host_rc="$viewer_rc"
elif ! grep -q '^cmux-ci: step ' "$out/host.log" 2>/dev/null; then
  # The host half was refused at submit: the EXIT trap cancels the queued viewer instead of letting it sit.
  echo "launch: $key host half on $host_mac was not accepted (exit $host_rc); viewer half cancelled:" >&2
  tail -5 "$out/host.log" >&2
  exit 5
fi
grep -E '^SSVP |step|cmux-ci run:' "$out/host.log" | tail -30
echo "launch: $key host exit $host_rc, viewer exit $viewer_rc; logs in $out" >&2
exit "$host_rc"
