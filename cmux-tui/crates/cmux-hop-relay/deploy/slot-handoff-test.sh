#!/usr/bin/env bash
# Exercises pop-start.sh's slot handoff without systemd (RFD 0142 M3): slot a serves, slot b starts
# with a take-over marker while STUN probes run, a must exit 0 and b must answer; then b hands back
# to a (the rollback path). Prints how many of the probes sent during each handoff went unanswered.
#
#   slot-handoff-test.sh path/to/cmux-hop-relay
set -euo pipefail
bin="$(realpath "${1:?usage: slot-handoff-test.sh CMUX_HOP_RELAY_BIN}")"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null || true' EXIT
mkdir -p "$work/slot-a" "$work/slot-b" "$work/run"
cp "$bin" "$work/slot-a/cmux-hop-relay"; cp "$bin" "$work/slot-b/cmux-hop-relay"
head -c 48 /dev/urandom | base64 > "$work/secret"
export HOP_RELAY_PREFIX="$work" HOP_RELAY_RUN_DIR="$work/run" HOP_RELAY_SECRET_FILE="$work/secret"
export HOP_RELAY_PORT="${TEST_PORT:-34790}" HOP_RELAY_PUBLIC_IP=127.0.0.1 HOP_RELAY_HEALTH="127.0.0.1:${TEST_HEALTH_PORT:-34800}"
probe() { "$bin" stun-check "127.0.0.1:$HOP_RELAY_PORT" "$@"; }

"$here/pop-start.sh" a 2>"$work/a1.log" & a=$!
for _ in $(seq 1 50); do probe --tries 1 --timeout-ms 200 >/dev/null 2>&1 && break; sleep 0.1; done
probe --tries 1 --timeout-ms 500 >/dev/null || { cat "$work/a1.log"; echo "slot a never answered" >&2; exit 1; }

handoff() { # from-pid to-slot label
  local from=$1 to=$2 label=$3 pid t0 code
  probe --tries 300 --timeout-ms 200 >"$work/$label.probe" 2>/dev/null &
  local prober=$!
  sleep 0.5
  [[ -S "$work/run/handoff.sock" ]] || { echo "$label: no handoff socket" >&2; exit 1; }
  touch "$work/run/take-over-$to"
  t0=$(date +%s%N)
  "$here/pop-start.sh" "$to" 2>"$work/$label.log" & pid=$!
  code=0; wait "$from" || code=$?
  echo "$label: old slot exited $code after $(( ($(date +%s%N) - t0) / 1000000 )) ms"
  [[ $code -eq 0 ]] || { cat "$work/$label.log"; exit 1; }
  [[ ! -e "$work/run/take-over-$to" ]] || { echo "$label: marker not consumed" >&2; exit 1; }
  wait "$prober" || true
  echo "$label: probes during handoff: $(cat "$work/$label.probe")"
  curl -fsS --max-time 2 "http://$HOP_RELAY_HEALTH/" >/dev/null && echo "$label: health answers on the same port"
  newpid=$pid
}
handoff "$a" b upgrade; b=$newpid
handoff "$b" a rollback
probe --tries 3 --timeout-ms 500
