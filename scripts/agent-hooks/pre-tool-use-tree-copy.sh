#!/bin/bash
# PreToolUse(Bash): refuse a whole checkout written into a temp folder (tree_copy.py beside this file; its
# docstring says why). A builtin screen first, so a call that names none of these costs no Python start.
input=$(cat)
case $input in
  *worktree* | *archive* | *clone* | *rsync* | *ditto* | *'cp '*) ;;
  *) exit 0 ;;
esac
judge="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/tree_copy.py"
[ -f "$judge" ] || exit 0
printf '%s' "$input" | python3 -I "$judge" 2>/dev/null
exit 0
