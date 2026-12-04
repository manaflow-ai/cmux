#!/usr/bin/env bash
# bash32-parse: skip (coproc needs bash 4; run it with a bash 4+ first on PATH)
# What an agent on another machine feels through cmux Remote, against one enrolled daemon:
#   scripts/measure/remote-agent-path.sh BIN ROUTE STATE_DIR [n=20] [mib=64]
# REMOTE_ROUTE_FLAGS adds route options to every call, split on spaces, e.g.
#   REMOTE_ROUTE_FLAGS="--via-machine FLEET_HOST" for a loopback route on another machine through
#   your own carrier (no inbound port), or "--wireguard-config wg.conf".
# BIN is a cmux with `remote exec` and `remote cp`; ROUTE the daemon's route (ws://HOST:PORT/); STATE_DIR
# the client state of a device the daemon already enrolled. Prints REMOTE-AGENT-PATH lines:
#   exec_cold_ms   p50/p95 of n `remote exec -- true` (a new link each: connect, Noise, open, spawn, exit)
#   exec_lines_ms  one exec printing 10000 lines (output streaming)
#   rtt_echo_ms    p50/p95 of n one-byte stdin -> stdout echoes through one live exec (a keystroke's echo)
#   cp_up_mibs / cp_down_mibs   one MIB MiB random file each way, sha256 checked
# Leaves nothing on the remote but its own temp files, which it removes.
set -euo pipefail
bin="$1" route="$2" state="$3" n="${4:-20}" mib="${5:-64}"
read -r -a route_flags < <(printf '%s\n' "${REMOTE_ROUTE_FLAGS:-}")
run() { "$bin" remote exec "$route" --state-dir "$state" "${route_flags[@]}" "$@"; }
now_ms() { date +%s%3N; }
pct() { sort -n | awk -v p="$1" '{a[NR]=$1} END {i=int((NR-1)*p+0.5)+1; print a[i]}'; }
# A private directory for every local scratch file, and the remote temp file once mktemp made it:
# both removed on any exit, a failed copy included.
work="" remote=""
cleanup() {
  if [ -n "$work" ]; then rm -rf "$work"; fi
  if [ -n "$remote" ]; then run -- rm -f "$remote" || true; fi
}
work=$(mktemp -d); trap cleanup EXIT

samples=()
for _ in $(seq 1 "$n"); do
  s=$(now_ms); run -- true; e=$(now_ms); samples+=($((e - s)))
done
printf '%s\n' ${samples[@]+"${samples[@]}"} > "$work/cold"
echo "REMOTE-AGENT-PATH exec_cold_ms p50=$(pct 0.5 < "$work/cold") p95=$(pct 0.95 < "$work/cold") n=$n"

s=$(now_ms); lines=$(run -- sh -c 'i=0; while [ $i -lt 10000 ]; do echo line$i; i=$((i+1)); done' | wc -l); e=$(now_ms)
echo "REMOTE-AGENT-PATH exec_lines_ms $((e - s)) lines=$lines"

# A keystroke's echo: one live `cat`, n single bytes written, each timed until it comes back.
fifo="$work/echo.fifo"; mkfifo "$fifo"
coproc ECHO { run -- cat < "$fifo"; }
echo_pid=$ECHO_PID # bash unsets ECHO_PID once the coprocess exits
exec 7> "$fifo"
: > "$work/rtt"
for _ in $(seq 1 "$n"); do
  s=$(now_ms); printf 'k' >&7; IFS= read -r -n1 -u "${ECHO[0]}" _; e=$(now_ms); echo $((e - s)) >> "$work/rtt"
done
exec 7>&-; rm -f "$fifo"; wait "$echo_pid" 2>/dev/null || true
echo "REMOTE-AGENT-PATH rtt_echo_ms p50=$(pct 0.5 < "$work/rtt") p95=$(pct 0.95 < "$work/rtt") n=$n"

local_file="$work/up.bin"; back="$work/back.bin"
# The remote's own mktemp names the remote file, so no guessable shared name.
remote=$(run -- mktemp)
head -c $((mib * 1048576)) /dev/urandom > "$local_file"
up=$("$bin" remote cp "$route" --state-dir "$state" "${route_flags[@]}" --json "$local_file" "remote:$remote")
down=$("$bin" remote cp "$route" --state-dir "$state" "${route_flags[@]}" --json "remote:$remote" "$back")
run -- rm -f "$remote"; remote=""
[ "$(sha256sum < "$local_file")" = "$(sha256sum < "$back")" ] || { echo "REMOTE-AGENT-PATH cp sha256 mismatch"; exit 1; }
rm -f "$local_file" "$back"
echo "REMOTE-AGENT-PATH cp_up $up"
echo "REMOTE-AGENT-PATH cp_down $down"
