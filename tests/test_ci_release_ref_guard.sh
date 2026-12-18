#!/usr/bin/env bash
# Regression guard: a Release macOS app run on a ref the release environment refuses must not go red.
# 2026-12-08/09: Release was dispatched four times on feat-cmux-next (runs 48149796284, 48169577968, 48193442812,
# 48278570557). The release environment allows only main, rc/** and v* tags, so each run could only fail, and each
# failure counted as a feat-cmux-next base red that nobody could fix. Every root job of release.yml (a job with no
# needs:) carries the release-ref condition, so on any other ref nothing runs and the run reads skipped; the
# refuse-release-ref job says why.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="${CMUX_RELEASE_WORKFLOW_FILE:-$ROOT_DIR/.github/workflows/release.yml}"
ALLOWED="(github.ref == 'refs/heads/main' || github.ref == 'refs/heads/feat-cmux-next' || startsWith(github.ref, 'refs/heads/rc/') || startsWith(github.ref, 'refs/tags/v'))"

job_block() {
  awk -v job="$1" '
    $0 == "  " job ":" { in_job = 1; next }
    in_job && /^  [A-Za-z0-9_-]+:/ { exit }
    in_job { print }
  ' "$WORKFLOW"
}

jobs="$(awk '/^jobs:/ { on = 1; next } on && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { sub(/:.*/, ""); sub(/^  /, ""); print }' "$WORKFLOW")"
[ -n "$jobs" ] || { echo "FAIL: no jobs found in $WORKFLOW" >&2; exit 1; }

fail=0
roots=0
while IFS= read -r job; do
  block="$(job_block "$job")"
  if [ "$job" = refuse-release-ref ]; then
    if ! grep -Fq "if: \${{ !$ALLOWED }}" <<<"$block" || ! grep -q '::warning' <<<"$block"; then
      echo "FAIL: refuse-release-ref must run only off the release refs and print a ::warning" >&2
      fail=1
    fi
    continue
  fi
  grep -Eq '^    needs:' <<<"$block" && continue
  roots=$((roots + 1))
  if ! grep -Fq "if: \${{ $ALLOWED }}" <<<"$block"; then
    echo "FAIL: release.yml root job '$job' must carry: if: \${{ $ALLOWED }}" >&2
    fail=1
  fi
done <<<"$jobs"

if ! grep -qx 'refuse-release-ref' <<<"$jobs"; then
  echo "FAIL: release.yml must keep a refuse-release-ref job that says why a run on another ref did nothing" >&2
  fail=1
fi

[ "$fail" = 0 ] || exit 1
echo "PASS: all $roots root jobs of release.yml run only on main, rc/** and v* tags"
