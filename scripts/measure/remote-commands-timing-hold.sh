#!/usr/bin/env bash
# The Linux target's hold for .github/workflows/screen-share-remote-commands-timing.yml. machine-join-e2e.ts
# runs it as the joined disposable user through `--bench` (argv: the acpmux binary), while the machine is
# joined and its daemon and share host run. It keeps the machine joined until the viewer job is done, then
# prints one JSON line (the harness keeps only that line as evidence) and exits, so the harness's own revoke,
# secret scan and user removal follow. It reads no secret and prints no address.
#
# The viewer job (another runner) cannot reach this one, so the hold ends by a time bound the workflow sets
# (REMOTE_TIMING_HOLD_S, default 1800 s, under the harness's 40 min bench bound) or, sooner, when the viewer
# writes the done marker through the joined machine itself: its last Run Command is
# `touch "$HOME/.remote-commands-timing-done"`, run in a terminal this machine opened for it. That marker is
# the same proof the viewer reads: a command typed on the Mac ran here.
set -uo pipefail
acpmux="${1:?usage: remote-commands-timing-hold.sh ACPMUX}"
hold_s="${REMOTE_TIMING_HOLD_S:-1800}"
[[ "$hold_s" =~ ^[0-9]{1,5}$ ]] || hold_s=1800
done_file="$HOME/.remote-commands-timing-done"
rm -f -- "$done_file"
started=$(date +%s)
ran=0
while :; do
  now=$(date +%s)
  if [[ -e "$done_file" ]]; then ran=1; break; fi
  (( now - started >= hold_s )) && break
  sleep 5
done
# The commands the viewer ran here (each writes one marker line; see the workflow's Run Command loop).
marks=0
[[ -f "$HOME/.remote-commands-timing-marks" ]] && marks=$(wc -l <"$HOME/.remote-commands-timing-marks" | tr -d ' ')
# The share host still up at the end (its status call answers), as a flag: the harness keeps plain values only.
share_up=false
"$acpmux" share-host status --json >/dev/null 2>&1 && share_up=true
printf '{"held_s":%d,"viewer_done":%s,"commands_seen":%d,"share_host_up":%s}\n' \
  "$(( $(date +%s) - started ))" "$([[ $ran == 1 ]] && echo true || echo false)" "${marks:-0}" "$share_up"
