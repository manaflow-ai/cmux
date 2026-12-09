#!/usr/bin/env bash
# nightly.yml resolve-nightly-cmux-tui-client: "Resolve cmux-tui client commit". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
#
# The step's notes, moved from nightly.yml:
# Never ship a stale build: more than 24 h behind the tip fails.
# This run executes the tip's nightly.yml against the resolved
# commit, so the resolved commit must carry the same file: run
# 37568319518 called a dSYM script its older build commit lacked.
# Preserve Chief lockfile repairs too: run 37724899486 selected an
# older published revision and failed cargo build --locked. The step
# scripts the workflow calls from that checkout must be the tip's (#30912).
set -euo pipefail
# Every track builds the app at the commit whose cmux-tui tree it bundles (resolve-newest-published:
# source_commit= is the build commit, key= its tree). nightly-next once built the tip's app with an older
# tree of the same daemon-capabilities.json (older-tree-for-tip.sh); NIGHTLY 4633054079301 (app e0381fe)
# then shipped cmux-tui f02f04ed, from before `cmux carrier supervise-hub` (https://github.com/manaflow-ai/cmux/pull/66520), and no Cloud machine
# connected. No older tree: prepare-require-cmux-tui-client.sh fails a bundle whose tree is not the app's.
# RC and universal tracks require both arm64 and x86_64 macOS slices from the
# resolved cmux-tui manifest (never pick an arm64-only feat-cmux-next manifest).
if [[ "${TRACK:-}" == rc || " ${NIGHTLY_COMPILE_ARCHS:-} " == *" x86_64 "* ]]; then
  export CMUX_TUI_TREE_REQUIRE_X86_64=1
fi
# Prints commit=, key=, source_commit=, tip_key=, behind= and
# behind_hours= lines and writes them to the step summary.
resolved="$(scripts/cmux-next/pin-cmux-tui.sh resolve-newest-published)"
printf '%s\n' "$resolved"
grep -Eq '^commit=[0-9a-f]{40}$' < <(printf '%s\n' "$resolved")
grep -Eq '^source_commit=[0-9a-f]{40}$' < <(printf '%s\n' "$resolved")
grep -Eq '^key=[0-9a-f]{40}$' < <(printf '%s\n' "$resolved")
printf '%s\n' "$resolved" >> "$GITHUB_OUTPUT"
