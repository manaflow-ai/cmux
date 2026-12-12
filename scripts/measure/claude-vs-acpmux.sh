#!/usr/bin/env bash
# Fleet measurement entry point. cmux-ci admits reviewed scripts/measure/*.sh
# only after their commit lands on main or feat-cmux-next.
#   cmux-ci run --class exclusive --measurement --label measure \
#     --script scripts/measure/claude-vs-acpmux.sh --ref <merged-sha> \
#     --arg=--arms=stdio,acpmux --arg=--runs=3
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
exec python3 "$repo_root/scripts/measure/claude-vs-acpmux.py" "$@"
