# Sourced by the `find` and `du` shims in cmux-next's bundled bin dir (never run on its own).
#
# Every program in a cmux terminal or agent chat has cmux as its macOS responsible process, so
# it inherits the person's grants to cmux (Documents, Desktop, Full Disk Access). It also means
# a look inside another app's container (`~/Library/Containers/<app>`, `~/Library/Group
# Containers/<group>`) is charged to cmux: macOS asks the person to let "cmux" access data from
# other apps, again for each walk (https://github.com/manaflow-ai/cmux/issues/74412: an agent's
# `du -skx ~/Library/Containers` in a disk cleanup, earlier its `find ~`).
#
# Disclaiming responsibility for terminal children would stop that, but would also strip the
# grants every `git status` in ~/Documents relies on. So the walkers agents reach for most
# skip those two folders when an agent runs them (`find` prunes them, `du` refuses an operand
# that holds them and sizes the rest); a person's own `find` or `du` is their action and runs
# unchanged. Naming a path inside one app's container still reads it.

# The roots macOS guards per app, under this home.
cmux_guard_roots() {
  printf '%s\n' "$HOME/Library/Containers" "$HOME/Library/Group Containers"
}

# Whether an agent runs this command: the variables cmux agent chats (acpmux) and the agent
# CLIs set for the commands they run. CMUX_READ_APP_DATA=1 turns the guard off (the person
# asked the agent to read that data); CMUX_GUARD_APP_DATA=1 turns it on for anyone.
cmux_guard_active() {
  [ "${CMUX_READ_APP_DATA:-}" = 1 ] && return 1
  [ "${CMUX_GUARD_APP_DATA:-}" = 1 ] && return 0
  [ -n "${ACPMUX_SESSION_ID:-}${CLAUDECODE:-}${CODEX_THREAD_ID:-}${GEMINI_CLI:-}${OPENCODE:-}" ]
}

# The next `$1` on PATH after this bin dir (and any other cmux build's guard shims), else the
# system's. A user's GNU find on PATH stays their find.
cmux_guard_next() {
  _name=$1
  _old_ifs=$IFS
  IFS=:
  for _dir in $PATH; do
    IFS=$_old_ifs
    [ -n "$_dir" ] || _dir=.
    [ -f "$_dir/cmux-app-data-guard.sh" ] && continue
    if [ -x "$_dir/$_name" ] && [ ! -d "$_dir/$_name" ]; then
      printf '%s\n' "$_dir/$_name"
      return 0
    fi
  done
  IFS=$_old_ifs
  printf '/usr/bin/%s\n' "$_name"
}

# The physical path of directory `$1`, or nothing when it is not a directory.
cmux_guard_real_dir() {
  [ -d "$1" ] || return 1
  (CDPATH= cd -P -- "$1" 2>/dev/null && pwd -P)
}

# For a walk starting at `$1`: one line per guarded root the walk would enter, as the path
# relative to `$1` ("." when `$1` is the root itself). Nothing when `$1` is a file, sits inside
# one app's container, or is beside the roots.
cmux_guard_roots_under() {
  _start=$(cmux_guard_real_dir "$1") || return 0
  cmux_guard_roots | while IFS= read -r _root; do
    _real=$(cmux_guard_real_dir "$_root") || continue
    if [ "$_start" = "$_real" ]; then
      printf '.\n'
    elif [ "$_start" = / ]; then
      printf '%s\n' "${_real#/}"
    else
      case "$_real" in "$_start"/*) printf '%s\n' "${_real#"$_start"/}" ;; esac
    fi
  done
}

# `$1` with find's -path glob characters escaped.
cmux_guard_glob_escape() {
  printf '%s' "$1" | sed 's/[][*?\\]/\\&/g'
}

cmux_guard_note() { # tool name, the path skipped, what happened instead
  printf "%s: %s: skipped by cmux: other apps' data, which macOS would ask the person to let cmux read. %s To read one app's data, name its folder inside; CMUX_READ_APP_DATA=1 reads all.\n" "$1" "$2" "$3" >&2
}
