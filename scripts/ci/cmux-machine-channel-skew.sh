#!/usr/bin/env bash
# Judge a Cloud machine build against the Mac apps still shipped, before its channel moves (cmuxterm-hq RFD 0247,
# docs/rfd/0247-cross-version-ci-matrix.md, Building row 1). Runs scripts/ci/protocol_skew_check.py with COMMIT as
# the server and the channel's current commit as the base, and writes:
#   OUT          line 1 "commit <sha> rc <exit>", then the check's output. cmux-machine-channel-point.sh reads it
#                (CLOUD_CHANNEL_SKEW_RESULT) instead of running the check again, and decides: a refusal holds the
#                channel, a check that could not run warns and moves.
#   the job summary ($GITHUB_STEP_SUMMARY, when set): the shipped builds judged and, per refusal, the build and
#                the method or key that broke.
# Always exits 0: the verdict is in OUT; holding is the point script's call (it knows CLOUD_CHANNEL_SKEW_OVERRIDE).
#
#   cmux-machine-channel-skew.sh COMMIT OUT
set -uo pipefail
commit=$1 out=$2
channel_url="${CLOUD_CHANNEL_URL:-https://files.cmux.com/cmux-tui/channels/cloud-machine.json}"
rc=0
text="$(scripts/ci/timeout.sh 600 python3 scripts/ci/protocol_skew_check.py \
  --channel-base "$channel_url" --head "$commit" 2>&1)" || rc=$?
printf '%s\n' "$text"
{ printf 'commit %s rc %s\n' "$commit" "$rc"; printf '%s\n' "$text"; } >"$out"

summary="${GITHUB_STEP_SUMMARY:-}"
[[ -n "$summary" ]] || exit 0
python3 - "$commit" "$rc" "$channel_url" "$text" >>"$summary" <<'PY' || echo "::warning::the skew job summary was not written"
import re, sys
commit, rc, channel_url, text = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
lines = text.splitlines()
last = next((l for l in reversed(lines) if l.startswith("protocol skew: ") and " refusal(s) against " in l), None)
refusals = [l.split("::error::protocol skew: ", 1)[1] for l in lines if l.startswith("::error::protocol skew: ")]
warnings = [l.split("::warning::protocol skew: ", 1)[1] for l in lines if l.startswith("::warning::protocol skew: ")]
notes = [l for l in lines if l.startswith("protocol skew: ") and l != last]
cell = lambda s: s.replace("|", "\\|")
print(f"### Shipped Mac apps vs Cloud machine build `{commit[:11]}`")
print()
if rc == 1 and last and refusals:
    print(f"**Held.** The Cloud machine channel stays where it is: `{commit[:11]}` would refuse "
          f"{len(refusals)} thing(s) a shipped Mac app sends.")
elif rc == 0 and last:
    print("**Pass.** No shipped Mac app is refused.")
else:
    print(f"**Not judged** (exit {rc}): the channel moves unjudged.")
print()
print(f"Base: the commit `{channel_url}` serves now.")
if last:
    print(f"Judged: {last.split(' refusal(s) against ', 1)[1]}.")
if refusals:
    print()
    print("| Shipped build | What breaks (method or key) |")
    print("| --- | --- |")
    for line in refusals:
        build, _, what = line.partition(": ")
        if build == "base":
            build = "the running channel's commit"
        elif not re.fullmatch(r"(nightly|stable|old) [0-9a-f]{11}|(nightly|stable) build \d+", build):
            # A new strict decoder names a path:line, not a build: every older peer meets it.
            build, what = "every shipped build", line
        print(f"| {cell(build)} | {cell(what)} |")
    print()
    print("Fix the skew, or set the repository variable `CLOUD_CHANNEL_SKEW_OVERRIDE` to the reason "
          "(a fix forward, a rollback) and re-run.")
for title, items in (("Warnings", warnings), ("Notes", notes)):
    if items:
        print()
        print(f"{title}:")
        for item in items:
            print(f"- {item}")
print()
PY
exit 0
