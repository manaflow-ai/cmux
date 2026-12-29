#!/usr/bin/env bash
# The privacy and egress registries, judged on the change that edits the code they list: egress_scan_guards.sh
#
# docs/privacy.md, config/network/allowlist.json, tests/egress_ungated.json and tests/egress_seeded.json each list
# what NEXT's source does (an outbound host, a connectivity host, an egress gate site, a seeded-secret test). These
# four tests live in ci-guards.yml's `ci` group, which a feat-cmux-next pull request never runs (fast-guards skips
# that base) and guard-steps-reached routes only on workflow, script and test changes, so a Swift or Rust change
# that adds a host or site merged green and the tip went red: 5 fix-forwards in the 7 days to 11-28 (#57217,
# #58104, #58409, #59244, #57325). ci/steps.toml `egress-scan-guards` runs them on the landing head of any change
# to the scanned source or a registry, each through new_red_only.sh so a red the base already has only warns.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
export CMUX_GUARDS_BASE_SHA="${CMUX_GUARDS_BASE_SHA:-$(git rev-parse -q --verify 'HEAD^1^{commit}' 2>/dev/null || true)}"
# In land-gates, staged_tests.py overlay writes ci-stable's scripts/ci and tests files onto the clean
# merge worktree. Without CMUX_GUARDS_HEAD_SHA, guard_delta.changed() diffs BASE against the dirty work
# tree, sees overlaid rule files (e.g. tests/test_outbound_hosts.py, tests/guard_delta.py), and falls
# back to four sequential whole-repo scans instead of scanning only the PR's HEAD^1..HEAD diff.
if [ -n "${CMUX_LAND_GATE_WORKTREE:-}" ] && [ -z "${CMUX_GUARDS_HEAD_SHA:-}" ]; then
  export CMUX_GUARDS_HEAD_SHA="$(git rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)"
fi

tests=(test_outbound_hosts test_network_allowlist test_egress_gate test_egress_seeded)
out_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/egress-scan-guards.XXXXXX")"
trap 'rm -rf -- "$out_dir"' EXIT

pids=()
i=0
while [ "$i" -lt "${#tests[@]}" ]; do
  t="${tests[$i]}"
  scripts/ci/new_red_only.sh "$t" -- python3 "tests/$t.py" > "$out_dir/$i.out" 2>&1 &
  pids+=("$!")
  i=$((i + 1))
done

rc=0
i=0
while [ "$i" -lt "${#tests[@]}" ]; do
  t="${tests[$i]}"
  wait "${pids[$i]}" || rc=1
  echo "::group::$t"
  cat "$out_dir/$i.out"
  echo "::endgroup::"
  i=$((i + 1))
done
exit "$rc"
