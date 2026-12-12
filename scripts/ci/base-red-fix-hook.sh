#!/bin/bash
# Claude Code PreToolUse(Bash) hook: refuses `gh pr create` of a second fix for a base red that already
# has an open fix pull request, and names it (base_red_fix_dedup.py --claude-hook). Every other command
# exits here without starting Python.
input=$(</dev/stdin)
case $input in
  *"pr create"*) printf '%s' "$input" | exec python3 -I "${BASH_SOURCE[0]%/*}/base_red_fix_dedup.py" --claude-hook ;;
esac
exit 0
