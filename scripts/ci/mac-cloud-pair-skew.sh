#!/usr/bin/env bash
# Mac<->cloud runtime pairs before the Cloud machine channel moves (cmuxterm-hq RFD 0247, Building row "Mac<->cloud
# runtime pairs"): scripts/ci/mac_cloud_pairs.py links real acpmux daemons, each shipped Mac build against COMMIT as
# the Cloud machine, and COMMIT's Mac side against the commit the channel serves now; then the same pairs with the
# Mac's terminal-host client (cmux-tui `remote connect --carrier`, a Cloud terminal read back). Writes:
#   OUT          line 1 "commit <sha> rc <exit>", then one line per cell; cmux-machine-channel-point.sh reads it
#                (CLOUD_CHANNEL_PAIRS_RESULT) and holds the channel on a cell that ran and failed
#   OUT.json     the receipt (every cell, builds, link time, reason)
#   the job summary ($GITHUB_STEP_SUMMARY, when set): one row per cell
# Always exits 0: holding is the point script's call (it knows CLOUD_CHANNEL_SKEW_OVERRIDE).
#
#   mac-cloud-pair-skew.sh COMMIT OUT
set -uo pipefail
commit=$1 out=$2
work="${MAC_CLOUD_PAIRS_WORK:-${RUNNER_TEMP:-/tmp}/mcp}"
rc=0
scripts/ci/timeout.sh 900 python3 scripts/ci/mac_cloud_pairs.py --head "$commit" --work "$work" \
  --kinds acpmux,terminal --out "$out" --json "$out.json" || rc=$?
# Killed by the timeout or crashed before writing: say so in the file, so the point script warns instead of reading
# another run's verdict.
if ! [[ -s "$out" && "$(head -n1 "$out")" == "commit $commit rc "* ]]; then
  printf 'commit %s rc %s\nunjudged window: the runner did not finish (exit %s)\n' "$commit" "$rc" "$rc" >"$out"
fi

summary="${GITHUB_STEP_SUMMARY:-}"
[[ -n "$summary" ]] || exit 0
python3 - "$commit" "$out" >>"$summary" <<'PY' || echo "::warning::the Mac<->cloud pairs job summary was not written"
import sys
commit, out = sys.argv[1], sys.argv[2]
lines = open(out).read().splitlines()[1:]
cells = [l for l in lines if l.startswith(("pass ", "red ", "unjudged "))]
broke = [l for l in cells if l.startswith(("red forward: ", "red reverse: "))]
cell = lambda s: s.replace("|", "\\|")
print(f"### Mac<->cloud runtime pairs, Cloud machine build `{commit[:11]}`")
print()
if broke:
    print(f"**Held.** {len(broke)} pair(s) did not link: the Cloud machine channel stays where it is.")
elif any(l.startswith("unjudged ") for l in cells):
    print("**Not judged in full.** Every pair that ran linked; the unjudged rows below have no result, so they are "
          "not a pass. They warn and do not hold the channel.")
elif cells:
    print("**Pass.** Every shipped Mac build links with this build, and this build links with the running channel.")
else:
    print("**Not judged**: no pair ran.")
print()
print("| Result | Pair |")
print("| --- | --- |")
for line in cells:
    verdict, _, rest = line.partition(" ")
    print(f"| {verdict} | {cell(rest)} |")
for line in lines:
    if line.startswith("mac-cloud pairs: "):
        print()
        print(line)
print()
PY
exit 0
