#!/usr/bin/env bash
# A CI reload runs on a share of the host's cores (the fleet worker's grant), so its
# xcodebuild must run no more jobs than that grant. Before, reload.sh passed no -jobs,
# so a build granted 7 cores of a 14-core mini compiled at one task per host core beside
# the host's PR jobs and other steps (load 136-167 on 14 cores, a checkout step killed
# at its timeout). A dev reload sets no grant and keeps xcodebuild's default.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

# Use the real function, not a copy.
eval "$(awk '/^reload_xcodebuild_jobs\(\) \{/,/^}/' "$ROOT/scripts/reload.sh")"
declare -F reload_xcodebuild_jobs >/dev/null || fail "reload_xcodebuild_jobs not found in reload.sh"

unset BUILD_JOBS CMUX_CI_CPU_GRANT CMUX_CI_CPU_BUDGET
[[ -z "$(reload_xcodebuild_jobs)" ]] || fail "a dev reload (no grant) must keep xcodebuild's default"

[[ "$(BUILD_JOBS=7 reload_xcodebuild_jobs)" == 7 ]] || fail "BUILD_JOBS=7 must give -jobs 7"
[[ "$(CMUX_CI_CPU_GRANT=4 reload_xcodebuild_jobs)" == 4 ]] || fail "CMUX_CI_CPU_GRANT=4 must give -jobs 4"
[[ "$(CMUX_CI_CPU_BUDGET=2 reload_xcodebuild_jobs)" == 2 ]] || fail "CMUX_CI_CPU_BUDGET=2 must give -jobs 2"
[[ "$(BUILD_JOBS=3 CMUX_CI_CPU_GRANT=9 CMUX_CI_CPU_BUDGET=12 reload_xcodebuild_jobs)" == 3 ]] \
  || fail "BUILD_JOBS (the worker's job count) must win over the raw grant"
for bad in 0 -1 abc 2x ""; do
  [[ -z "$(BUILD_JOBS="$bad" reload_xcodebuild_jobs)" ]] || fail "BUILD_JOBS='$bad' must be ignored"
done
[[ "$(BUILD_JOBS=0 CMUX_CI_CPU_GRANT=5 reload_xcodebuild_jobs)" == 5 ]] \
  || fail "an invalid BUILD_JOBS must fall through to the grant"

# The build passes the count to xcodebuild, before the build action.
grep -Fq 'XCODEBUILD_JOBS="$(reload_xcodebuild_jobs)"' "$ROOT/scripts/reload.sh" \
  || fail "reload.sh does not take xcodebuild's -jobs from reload_xcodebuild_jobs"
jobs_line="$(grep -n 'XCODEBUILD_ARGS+=(-jobs "$XCODEBUILD_JOBS")' "$ROOT/scripts/reload.sh" | cut -d: -f1)"
build_line="$(grep -n '^XCODEBUILD_ARGS+=(build)$' "$ROOT/scripts/reload.sh" | cut -d: -f1)"
[[ -n "$jobs_line" && -n "$build_line" && "$jobs_line" -lt "$build_line" ]] \
  || fail "-jobs must be added to XCODEBUILD_ARGS before the build action"

echo "PASS: reload.sh runs xcodebuild within the CPU grant"
