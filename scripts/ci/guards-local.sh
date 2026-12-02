#!/usr/bin/env bash
# Run the CI guard suite (ci-guards.yml) locally in about a minute, no build.
#
#   scripts/ci/guards-local.sh               the fast set (ci-guards.yml's `ci` group);
#                                            stamps HEAD on a pass in a clean tree
#   scripts/ci/guards-local.sh --all         every guard group (also stamps)
#   scripts/ci/guards-local.sh --group X     only group X (no stamp)
#   scripts/ci/guards-local.sh --list        show the plan
#
# The "CI fast guards" check runs this same script. A clean full pass writes
# ${XDG_CACHE_HOME:-~/.cache}/cmux-guards/pass/<HEAD sha>, which the agent
# merge guard accepts for `gh pr merge --admin` on that head.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/cmux-guards"
packages=(PyYAML==6.0.3 bashlex==0.18)
venv="${CMUX_GUARDS_VENV:-$cache/venv-$(printf '%s ' "${packages[@]}" | shasum | cut -c1-12)}"

# A venv counts only once its packages import. A job killed mid `pip install` (the
# fast-guards job's timeout) used to leave bin/python3 with no PyYAML, and every
# later run on that runner reused it and failed with "needs PyYAML" (main red,
# 2026-12-02). So build in a private directory and move it into place only whole;
# a half-built or stale venv is replaced, and a job that loses the rename race to
# a concurrent job uses whichever whole venv is there.
venv_ready() { [[ -x "$1/bin/python3" ]] && "$1/bin/python3" -c 'import yaml, bashlex' 2>/dev/null; }

if ! venv_ready "$venv"; then
  mkdir -p "$(dirname "$venv")"
  build="$(mktemp -d "$venv.build.XXXXXX")"
  python3 -m venv "$build"
  "$build/bin/python3" -m pip install --quiet --disable-pip-version-check --no-input "${packages[@]}"
  if [[ -e "$venv" ]] && ! venv_ready "$venv"; then
    stale="$(mktemp -d "$venv.stale.XXXXXX")"
    mv "$venv" "$stale/" 2>/dev/null || true
    rm -rf "$stale"
  fi
  if mv -T "$build" "$venv" 2>/dev/null || { [[ ! -e "$venv" ]] && mv "$build" "$venv"; }; then
    :
  elif venv_ready "$venv"; then
    rm -rf "$build"
  else
    venv="$build"
  fi
fi

export PATH="$venv/bin:$PATH"
exec python3 "$root/scripts/ci/run_ci_guards.py" "$@"
