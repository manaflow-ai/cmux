#!/usr/bin/env bash
# nightly.yml build-nightly-app "Build nightly app (Release)" (app-build-release.sh): the compile cache's
# last hits line and which cache the build used, into the job summary. Usage: LOG CACHE, where CACHE is
# fleet, unavailable (fleet-compilation-cache.sh stayed local: no fleet socket), cold (decide asked for
# a cold cache), fallback (local retry), host_disabled (kept host root) or disabled (uncached retry).
# Optional seconds: setup, host, seed, preflight, build, retry. The checks API returns notices
# even when the job summary is UI-only. Never forward paths, build output or raw settings.
set -uo pipefail
log="$1" cache="${2:-}"
[[ -n "${GITHUB_STEP_SUMMARY:-}" || "${GITHUB_ACTIONS:-}" == true ]] || exit 0
# Both of Xcode 26.6's forms: "N hits / M cacheable tasks (P%)" and the compact "N/M cacheable tasks"
# (scripts/ci/build_metrics.py CACHE_SUMMARY_RE).
line="$(grep -oE '[0-9]+ *(hits? *)?/ *[0-9]+ +cacheable tasks?' "$log" 2>/dev/null | tail -n 1)"
hits=unknown tasks=unknown
if [[ "$line" =~ ^([0-9]{1,9})[^0-9]*/[[:space:]]*([0-9]{1,9})[[:space:]] ]]; then
  if (( 10#${BASH_REMATCH[1]} <= 10#${BASH_REMATCH[2]} )); then
    hits=$((10#${BASH_REMATCH[1]})) tasks=$((10#${BASH_REMATCH[2]}))
  fi
fi
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
  case "$cache" in
    fleet|disabled) kind=$cache ;;
    host_disabled) kind=disabled ;;
    unavailable|cold) kind=local ;;
    fallback) kind=local_retry ;;
    *) kind=unknown ;;
  esac
  shift
  if (( $# )); then shift; fi
  phases=""
  for field in setup host seed preflight build retry; do
    value="${1:-unknown}"
    if [[ ! "$value" =~ ^[0-9]{1,9}$ && ! ( "$field" == retry && "$value" == none ) ]]; then value=unknown; fi
    phases="$phases ${field}_s=$value"
    if (( $# )); then shift; fi
  done
  echo "::notice title=Nightly Release compile::v=1 cache=$kind hits=$hits tasks=$tasks$phases" || true
fi
[[ -n "${GITHUB_STEP_SUMMARY:-}" ]] || exit 0
{
  if [[ "$hits" != unknown ]]; then
    percent=0
    ((tasks > 0)) && percent=$((hits * 100 / tasks))
    echo "- compile cache: $hits hits / $tasks cacheable tasks ($percent%), $((tasks - hits)) missed"
  else
    echo "- compile cache: no hits line in the build log"
  fi
  case "$cache" in
    host_disabled) echo "- cache: disabled for the kept host root" ;;
    disabled) echo "- cache: disabled on retry" ;;
    fleet) echo "- cache: fleet cache" ;;
    unavailable) echo "- cache: local cache (the fleet cache was unavailable)" ;;
    cold) echo "- cache: local cache (a cold-cache run)" ;;
    fallback) echo "- cache: local cache after the fleet cache failed" ;;
    *) echo "- cache: unknown" ;;
  esac
} >> "$GITHUB_STEP_SUMMARY" || true
