#!/usr/bin/env bash
# Tests the CI v2 GUI-grant conversion touches (lane/civ2-gui-grant).
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
rc=0
for t in tests/test_cmux_next_media_runner_scope.py tests/test_ci_session_label_routing.py \
  tests/test_cmux_next_media_defer_keeps_clips.py tests/test_base_autofix_pushed_exports.py \
  tests/test_runs_on_labels.py tests/test_ci_runs_on_fallback.py tests/test_ci_runs_on_live_set.py \
  tests/test_ci_runs_on_values.py tests/test_ci_linux_runs_on_no_variable.py tests/test_ci_mac_grants.py \
  tests/test_ci_side_lane_capability_labels.py tests/test_ci_side_lane_placement.py \
  tests/test_nightly_next_launch_smoke.py tests/test_cmux_next_pr_autofix_settings.py \
  tests/test_cmux_next_base_autofix_finishes.py tests/test_ci_frame_pacing_bench_files.py \
  tests/test_ci_frame_pacing_golden.py tests/test_ci_warm_sources.py tests/test_script_module_loads.py \
  tests/test_single_host_fallbacks.py tests/test_ci_single_host_fallbacks.py \
  scripts/ci/tests/test_check_runs_on_pools.py; do
  [ -f "$t" ] || continue
  out=$(python3 "$t" 2>&1); r=$?
  echo "rc=$r $t"
  if [ "$r" -ne 0 ]; then rc=1; printf '%s\n' "$out" | grep -E '^(FAIL|ERROR)|Error' | head -12; fi
done
exit "$rc"
