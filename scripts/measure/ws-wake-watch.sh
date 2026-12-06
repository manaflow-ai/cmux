#!/bin/zsh
# Read-only observation on a bench host (cmux20): who sends the frames that wake a bench app's WebSocket thread.
#
#   ws-wake-watch.sh OUT_DIR APP_REGEX [WAIT_S]
#
# Waits up to WAIT_S (default 14400) for a "cmux DEV" process whose command line matches APP_REGEX (the bench
# app's bundle path, so another app on the host never matches). 240 s after it starts: lsof of the app and of every
# acpmux / cmux-tui process, then a 20 s all-process System Trace whose syscall table is exported to sys.xml.
# OUT_DIR/state is waiting -> launched -> done (or nopid / failed); OUT_DIR is the caller's, never /tmp.
set -u
D=${1:?OUT_DIR}; RE=${2:?APP_REGEX}; WAIT=${3:-14400}
rm -rf "$D"; mkdir -p "$D" || exit 2
echo waiting > "$D/state"
end=$((SECONDS + WAIT)); P=
while (( SECONDS < end )); do
  for q in $(pgrep -x "cmux DEV"); do ps -o args= -p $q | grep -qE "$RE" && P=$q; done
  [[ -n $P ]] && break
  sleep 5
done
[[ -z $P ]] && { echo nopid > "$D/state"; exit 1; }
echo $P > "$D/pid"; echo launched > "$D/state"; sleep 240
ps -axo pid,ppid,comm > "$D/ps.txt"
lsof -nP -p $P > "$D/lsof-app.txt" 2>&1
for q in $(pgrep -f 'acpmux|cmux-tui'); do echo "== $q $(ps -o comm= -p $q)"; lsof -nP -a -p $q -i 2>/dev/null; lsof -nP -a -p $q -U 2>/dev/null; done > "$D/lsof-daemons.txt"
# The peer of each of the app's loopback TCP connections: every listener and every local TCP connection, with
# its process (the app's WebSocket peers are local servers).
lsof -nP -iTCP -sTCP:LISTEN > "$D/lsof-listen.txt" 2>&1
lsof -nP -iTCP@127.0.0.1 > "$D/lsof-loopback.txt" 2>&1
ps -axo pid,ppid,args > "$D/ps-args.txt"
# What the app logs, its WebKit content processes' logs among them (WebKit's LogStream relays them through the
# app's "Log work queue", whose allocations keep JavaScriptCore's libpas scavenger thread awake).
log show --last 60s --style compact --info --debug --predicate "processID == $P" > "$D/log-app.txt" 2>&1
for q in $(pgrep -f 'com.apple.WebKit.WebContent'); do echo "== $q $(ps -o args= -p $q | cut -c1-200)"; done > "$D/webcontent.txt"
xcrun xctrace record --template 'System Trace' --all-processes --time-limit 20s --no-prompt --output "$D/t.trace" > "$D/rec.log" 2>&1
xcrun xctrace export --input "$D/t.trace" --output "$D/sys.xml" \
  --xpath '/trace-toc/run[@number="1"]/data/table[@schema="syscall"]' > "$D/exp.log" 2>&1
rm -rf "$D/t.trace"
[[ -s "$D/sys.xml" ]] && echo done > "$D/state" || echo failed > "$D/state"
