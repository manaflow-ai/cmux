#!/usr/bin/env bash
# Moved out of the workflow to keep the workflow under its size budget (tests/test_ci_workflow_file_size.py).
set -euo pipefail
work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/ci-infra-local.XXXXXXXX") || exit 0
trap 'rm -rf "$work"' EXIT
src="" sha="" how="" pin="${CI_INFRA_PIN:-}"
if [[ -n "$pin" && ! "$pin" =~ ^[0-9a-f]{40}$ ]]; then
  echo "::warning::vars.CI_INFRA_PIN is not a full commit sha: this job runs its in-tree scripts/ci"; exit 0
fi
cache="${RUNNER_TOOL_CACHE:-${HOME:-/nonexistent}/.cache}/cmux-ci-infra"
m="${GLAEDA_GIT_MIRROR_DIR:-/Users/Shared/cmux-build-fleet/git}/cmux.git"
# NEXT's decide hands the public commit to later jobs. Read that exact commit
# before trying an independently refreshed host install. Keep pins and RCs as-is.
decision_ref=""
if [[ "${GITHUB_JOB:-}:${GITHUB_REF:-}" == decide:refs/heads/nightly-next && -z "$pin" ]]; then
  export GIT_NO_LAZY_FETCH=1
  decision_ref=$(git --git-dir="$m" rev-parse -q --verify 'refs/heads/ci-infra/stable^{commit}' 2>/dev/null || true)
fi
host_install() {
  for base in "${CMUX_INFRA_LOCAL_DIR:-/Users/cmux/.local/share/cmux-infra/current}" /Users/Shared/cmux-build-fleet/cmux-infra/current; do
    for sub in cmux/scripts/ci scripts/ci; do
      if [ -d "$base/$sub" ]; then
        src="$base/$sub"; sha=$(cat "$base/.cmux-infra-sha" 2>/dev/null || true); how="host install ($base)"; break 2
      fi
    done
  done
}
if [[ "$pin" =~ ^[0-9a-f]{40}$ ]]; then
  if [ -f "$cache/$pin/.complete" ] && [ -d "$cache/$pin/scripts/ci" ]; then
    src="$cache/$pin/scripts/ci"; sha=$(cat "$cache/$pin/.cmux-infra-sha" 2>/dev/null || true); how="local tool-cache (pin)"
  fi
elif [ -z "$decision_ref" ]; then
  host_install
fi
if [ -z "$src" ]; then
  ref=${decision_ref:-refs/heads/ci-infra/stable}; [[ "$pin" =~ ^[0-9a-f]{40}$ ]] && ref=$pin
  if [ -d "$m" ] && git --git-dir="$m" cat-file -e "${ref}^{tree}" 2>/dev/null; then
    mkdir -p "$work/mirror"
    if git --git-dir="$m" archive "$ref" scripts/ci 2>/dev/null | tar -x -C "$work/mirror" && [ -d "$work/mirror/scripts/ci" ]; then
      src="$work/mirror/scripts/ci"; sha=$(git --git-dir="$m" show "$ref:.cmux-infra-sha" 2>/dev/null | tr -d '[:space:]' || true); how="local git mirror"
    fi
  fi
fi
if [ -z "$src" ] && [ -n "$decision_ref" ]; then
  decision_ref=""
  host_install
fi
if [ -z "$src" ] && [ -z "$pin" ] && [ -d "$cache" ]; then
  best=""
  for entry in "$cache"/*; do
    name="${entry##*/}"
    [[ "$name" =~ ^[0-9a-f]{40}$ ]] && [ -f "$entry/.complete" ] && [ -d "$entry/scripts/ci" ] || continue
    if [ -z "$best" ] || [ "$entry/.complete" -nt "$best/.complete" ]; then best="$entry"; fi
  done
  if [ -n "$best" ]; then
    src="$best/scripts/ci"; sha=$(cat "$best/.cmux-infra-sha" 2>/dev/null || true); how="local tool-cache"
  fi
fi
[ -n "$src" ] || { echo "cmux-infra local overlay: no local copy present; using in-tree scripts/ci (zero network)"; exit 0; }
n=0
# Only this job's staged checkout. A reused workspace can contain stale siblings.
d="$(dirname "${BASH_SOURCE[0]}")/.."
for f in "$d"/*; do
  [ -e "$src/${f##*/}" ] || continue
  cp -R "$src/." "$d/" && n=1 || true
  break
done
if [ "$n" -eq 1 ] && [ -n "$decision_ref" ]; then
  echo "CI_INFRA_REF_SHA=$decision_ref" >> "$GITHUB_ENV"
fi
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] && echo "CI_INFRA_SHA=$sha" >> "$GITHUB_ENV"
echo "cmux-infra local overlay (${sha:+${sha:0:12}, }$how, zero network): laid over $n checkout(s)"
