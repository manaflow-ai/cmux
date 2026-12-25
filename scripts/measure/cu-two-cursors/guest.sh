#!/bin/bash
# cu-two-cursors inside the guest's login session (cu-two-cursors.sh starts it as a LaunchAgent, so it
# runs in the console user's Aqua session, where the agent cursors and the video can draw). ctc.py
# does the run; this writes its exit code to $D/status for the host to collect.
set -u
D=/Users/lume/ctc
mkdir -p "$D/out"
/usr/bin/python3 -I "$D/ctc.py" "$D" >"$D/out/ctc.stdout" 2>"$D/out/ctc.stderr"
echo $? >"$D/status"
