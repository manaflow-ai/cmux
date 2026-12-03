#!/usr/bin/env bash
# Moved verbatim from the 'Scheduler grants for named Mac jobs' step of .github/workflows/cmux-next.yml.
# Run as `bash -e`, the step's default shell.
# Why: note-472
set +e
tip="$RUNNER_TEMP/grant-tip/scripts/ci"; mkdir -p "$tip"; src=scripts/ci
for f in mac_grants.py mac-grants.json; do
  curl -fsS --max-time 10 -o "$tip/$f" "https://raw.githubusercontent.com/$GITHUB_REPOSITORY/$BASE_REF/scripts/ci/$f" || rm -f "$tip/$f"
done
[ -f "$tip/mac_grants.py" ] && [ -f "$tip/mac-grants.json" ] && src="$tip"
if [ -f "$src/mac_grants.py" ] && [ -f "$src/mac-grants.json" ]; then python3 "$src/mac_grants.py"; fi
