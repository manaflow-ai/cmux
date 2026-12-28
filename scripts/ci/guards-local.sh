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

python3 "$root/scripts/ci/ensure_guard_venv.py" "$venv" "${packages[@]}"

export PATH="$venv/bin:$PATH"
# Rule #0 (Yield-If-Set): expose live local prismd socket to guard runners when available.
if [[ -f "$root/scripts/lib/prism-local-env.sh" ]]; then
  # shellcheck source=scripts/lib/prism-local-env.sh
  source "$root/scripts/lib/prism-local-env.sh"
  cmux_prism_export_daemon_socket
fi
exec "$venv/bin/python3" "$root/scripts/ci/run_ci_guards.py" "$@"
