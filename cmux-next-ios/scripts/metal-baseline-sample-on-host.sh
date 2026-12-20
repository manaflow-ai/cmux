#!/bin/bash
# metal-baseline-sample-on-host.sh SLOT SECONDS OUT [startmarker] [delay] (run on the slot's host, metal-baseline-ios.sh): waits for the slot app's bench to print startmarker in its log,
# waits delay seconds more, then samples the app's process (1 ms) for SECONDS into ~/metal-traces/OUT.sample.txt
slot=$1; secs=$2; out=$3; marker=${4:-'"start":true'}; delay=${5:-0}
mkdir -p ~/metal-traces; rm -f ~/metal-traces/$out.sample.txt
root=~/ios-live/slots/$slot
for i in $(seq 1 4000); do
  f=$(find $root/sims -path '*/Documents/chat-bench.log' -newer $root/launch.env 2>/dev/null | head -n 1)
  if [ -n "$f" ] && grep -q "$marker" "$f"; then break; fi
  sleep 0.5
done
sleep "$delay"
pid=$(pgrep -n -f "slots/$slot/sims/.*/CmuxMobileApp.app/CmuxMobileApp$" || pgrep -n -f "slots/$slot/sims/.*/CmuxMobileApp.app/CmuxMobileApp")
echo "pid $pid log $f"
sample "$pid" "$secs" 1 -mayDie -file ~/metal-traces/$out.sample.txt 2>&1 | tail -2
ls -la ~/metal-traces/$out.sample.txt
