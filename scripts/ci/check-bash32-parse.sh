#!/usr/bin/env bash
# Check shell scripts against the macOS /bin/bash (3.2) before a job runs them.
#
# Usage: scripts/ci/check-bash32-parse.sh [--every] [--no-parse] [FILE ...]
#
# Default (the nightly's and stable's signing steps): parses every scripts/ci/**/*.sh and scripts/measure/*.sh file,
# and every scripts/**.sh path that a scripts/ci file or a FILE (a workflow) mentions; a script named for the Mac
# must not call mapfile or readarray.
#
# --every (the bash 3.2 guard: signing-keychain-macos.yml's bash32-syntax job and the step table's bash32-scripts
# step, each given every workflow, composite action and step table file): every shell script a job can run. That is
# every scripts/ci, scripts/measure and .github script, every one a scripts/ci file or a FILE names by path, and
# every one those scripts name in turn. Each must parse, and must use nothing bash 3.2 lacks (the awk program below:
# mapfile, readarray, declare -A, ${x,,}, |&, &>>, wait -n, ...): those parse under 3.2 and fail only when the line
# runs.
# Why not by default: the nightly signs with this file from its own commit but checks the build's tree, which can be
# older (nightly.yml "Parse signing and notarize scripts"), and an older tree has no skip lines.
#
# --no-parse leaves the parse out (a Linux runner with no bash 3.2; CMUX_PARSE_BASH picks the bash that parses).
# Exits 1 and names each file (and line) that fails.
#
# A script that never runs under macOS /bin/bash (a Linux-only job, a cmux-vmd host) or needs bash 4 on purpose says
# so on a line of its own, and is skipped:
#   # bash32-parse: skip (WHY)
# A line only Linux reaches (behind /proc, flock or a Linux runner's variable) ends with `# bash32-parse: ok (WHY)`.
#
# Why: bash 3.2 rejects some scripts that bash 5 (Linux CI) accepts, and when a script has an EXIT trap, bash 3.2
# exits 0 on that parse error. nightly-next runs 39014131817 and 39014922771 "notarized" without a staple that way,
# and only the syspolicy gate stopped them. A bash 4 builtin parses and then fails: cmux#68321 put mapfile in
# scripts/ci/ios_fast_verdict.sh, and from then on the ios-fast job reran no failed kit case on a Mac (run
# 46529920060: "mapfile: command not found"). This check read mapfile then only in scripts named for the Mac, and
# its job skips a feat-cmux-next pull request.
set -euo pipefail

every=0
parse=1
while [ $# -gt 0 ]; do
  case "$1" in
    --every) every=1; shift ;;
    --no-parse) parse=0; shift ;;
    *) break ;;
  esac
done
PARSE_BASH="${CMUX_PARSE_BASH:-/bin/bash}"
ROOT_DIR="${CMUX_PARSE_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
cd "$ROOT_DIR"

if [ "$parse" = 1 ]; then
  echo "Parsing with $PARSE_BASH: $("$PARSE_BASH" -c 'echo "$BASH_VERSION"')"
fi
for file in "$@"; do
  if [ ! -f "$file" ]; then
    echo "::error::$file does not exist" >&2
    exit 1
  fi
done

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# Tracked files only when this is a checkout: a stale untracked file in a reused self-hosted workspace is not this
# commit's script.
in_git=0
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then in_git=1; fi

if [ "$every" = 0 ]; then
  {
    if [ -d scripts/ci ]; then
      if [ "$in_git" = 1 ]; then git ls-files 'scripts/ci/*.sh' 'scripts/ci/**/*.sh'
      else find scripts/ci -type f -name '*.sh' -print; fi
      # Scripts that scripts/ci calls by path (for example scripts/verify-app-bundle-channel-metadata.sh from
      # notarize-nightly-dmg.sh).
      grep -rhoE 'scripts/[A-Za-z0-9_./-]+\.sh' scripts/ci || true
    fi
    # scripts/measure runs on fleet Macs under /bin/bash 3.2 too (cmux-ci steps).
    if [ -d scripts/measure ]; then
      if [ "$in_git" = 1 ]; then git ls-files 'scripts/measure/*.sh'
      else find scripts/measure -type f -name '*.sh' -print; fi
    fi
    for file in "$@"; do grep -oE 'scripts/[A-Za-z0-9_./-]+\.sh' "$file" || true; done
  } | LC_ALL=C sort -u >"$work/scripts"
else
  # The shell scripts a path can name.
  if [ "$in_git" = 1 ]; then git ls-files -- '*.sh'
  else find . -name .git -prune -o -type f -name '*.sh' -print | sed 's|^\./||'; fi | LC_ALL=C sort -u >"$work/known"
  # names_in LIST: the known scripts the files in LIST name by path. `bash scripts/x.sh`, `"$root/scripts/x.sh"`,
  # `../scripts/x.sh` and `.nightly-signing-control/scripts/x.sh` all name scripts/x.sh.
  names_in() {
    [ -s "$1" ] || return 0
    { tr '\n' '\0' <"$1" | xargs -0 grep -IhoE '[A-Za-z0-9_./-]+\.sh' -- 2>/dev/null || true; } \
      | awk '{
          p = $0
          while (p ~ /^\.\.?\//) sub(/^\.\.?\//, "", p)
          sub(/^\/+/, "", p)
          print p
          while ((i = index(p, "/")) > 0) { p = substr(p, i + 1); if (index(p, "/")) print p }
        }' \
      | LC_ALL=C sort -u | LC_ALL=C comm -12 - "$work/known"
  }
  grep -E '^(scripts/(ci|measure)|\.github)/' "$work/known" >"$work/scripts" || true
  {
    # Every scripts/ci file, not only its shell scripts: a Python or JSON file there names scripts too.
    if [ -d scripts/ci ]; then
      if [ "$in_git" = 1 ]; then git ls-files scripts/ci; else find scripts/ci -type f -print; fi
    fi
    printf '%s\n' "$@"
    cat "$work/scripts"
  } >"$work/sources"
  # And every script those name, until a round finds none new.
  while :; do
    names_in "$work/sources" | LC_ALL=C comm -23 - "$work/scripts" >"$work/new"
    [ -s "$work/new" ] || break
    LC_ALL=C sort -u -o "$work/scripts" "$work/scripts" "$work/new"
    mv "$work/new" "$work/sources"
  done
fi

# On disk (a workflow can name a script only another branch has, and a sparse checkout leaves some out; the step
# that runs it fails on its own) and not marked as never run under macOS /bin/bash.
: >"$work/present"
while IFS= read -r script; do
  if [ -n "$script" ] && [ -f "$script" ]; then printf '%s\n' "$script" >>"$work/present"; fi
done <"$work/scripts"
: >"$work/skips"
if [ -s "$work/present" ]; then
  tr '\n' '\0' <"$work/present" | xargs -0 grep -m1 -HE '^# bash32-parse: skip \(.+\)' -- >"$work/skips" || true
fi
while IFS= read -r skip; do
  echo "Skipped ${skip%%:*}: ${skip#*:}"
done <"$work/skips"
cut -d: -f1 "$work/skips" | LC_ALL=C sort -u >"$work/skipped"
LC_ALL=C sort -u "$work/present" | LC_ALL=C comm -23 - "$work/skipped" >"$work/check"

failed=0
checked=0
while IFS= read -r script; do
  checked=$((checked + 1))
  if [ "$parse" = 1 ] && ! "$PARSE_BASH" -n "$script"; then
    echo "::error file=$script::does not parse under $PARSE_BASH" >&2
    failed=1
  fi
  # bash 4 builtins parse under 3.2 but fail when run (exit 127): the kit's simulator step died on mapfile from
  # #60888 on. A script named for the Mac runs on its /bin/bash. (--every reads every script for more, below.)
  if [ "$every" = 0 ]; then
    case "$script" in
      *mac*|*Mac*)
        if grep -nE '^[[:space:]]*(mapfile|readarray)[[:space:]]' "$script" >&2; then
          echo "::error file=$script::uses mapfile/readarray, which macOS /bin/bash 3.2 does not have" >&2
          failed=1
        fi
        ;;
    esac
  fi
done <"$work/check"

if [ "$every" = 1 ]; then
  # What bash 3.2 lacks, each named with the bash that added it. A comment, a line marked `# bash32-parse: ok (WHY)`
  # and the body of a quoted heredoc (<<'X': data, such as a Python program) are not read; an unquoted heredoc's
  # body is read for expansions only. A heredoc that never ends (a `<<` misread) is read as code after all.
  cat >"$work/bash4.awk" <<'AWK'
function hit(file, n, what, raw,   t) {
  t = raw; sub(/^[ \t]+/, "", t)
  printf "%s:%d: %s: %s\n", file, n, what, t
}
function check(file, n, raw, body,   s) {
  if (raw ~ /#[ \t]*bash32-parse:[ \t]*ok[ \t]*[(][^)]+[)]/) return
  if (raw ~ /^[ \t]*#/) return
  s = raw
  sub(/[ \t]#.*$/, "", s)
  # Expansions: these work in an unquoted heredoc's body too.
  if (s ~ /[$][{][A-Za-z_][A-Za-z0-9_]*([[][^]]*[]])?[,^]/) hit(file, n, "${var,,} / ${var^^} case change (bash 4.0)", raw)
  if (s ~ /[$][{][A-Za-z_][A-Za-z0-9_]*([[][^]]*[]])?@[QEPAaKkUuL][}]/) hit(file, n, "${var@Q} transformation (bash 4.4)", raw)
  if (s ~ /[$][{]#?[A-Za-z_][A-Za-z0-9_]*[[]-[0-9]/) hit(file, n, "negative array index ${a[-1]} (bash 4.3)", raw)
  if (s ~ /[$][{][A-Za-z_][A-Za-z0-9_]*([[][^]]*[]])?:[^:}+=?-][^:}]*:[ \t]*-/) hit(file, n, "negative substring length ${x:0:-1} (bash 4.2)", raw)
  if (s ~ /[$](EPOCHSECONDS|EPOCHREALTIME|BASHPID|SRANDOM|BASH_ARGV0)([^A-Za-z0-9_]|$)/ || s ~ /[$][{](EPOCHSECONDS|EPOCHREALTIME|BASHPID|SRANDOM|BASH_ARGV0)[}]/) hit(file, n, "a variable bash 3.2 does not set ($EPOCHSECONDS, $BASHPID, ...)", raw)
  if (body) return
  # Commands and syntax.
  if (s ~ /(^|[;&|({!]|[$][(]|(^|[^A-Za-z0-9_-])(then|do|else|if|elif|while|until|time)[ \t])[ \t]*(mapfile|readarray|coproc)([ \t]|$)/) hit(file, n, "mapfile / readarray / coproc (bash 4.0)", raw)
  if (s ~ /(^|[;&|({ \t])(declare|typeset|local|readonly)[ \t]+-[A-Za-z]*[Aglnu]/) hit(file, n, "declare -A / -g / -n / -l / -u (bash 4.0 to 4.3)", raw)
  if (s ~ /(^|[^|])[|]&([ \t]|$)/) hit(file, n, "|& (bash 4.0)", raw)
  if (s ~ /&>>/) hit(file, n, "&>> (bash 4.0)", raw)
  if (s ~ /(^|[ \t])[{][A-Za-z_][A-Za-z0-9_]*[}](<|>)/) hit(file, n, "{fd}> named descriptor (bash 4.1)", raw)
  if (s ~ /(^|[;&|({!]|[ \t])wait[ \t]+-[A-Za-z]*[nfp]/) hit(file, n, "wait -n / -f / -p (bash 4.3)", raw)
  if (s ~ /([[][[]?|(^|[^A-Za-z0-9_-])test)[ \t]+(![ \t]+)?-v[ \t]/) hit(file, n, "test -v (bash 4.2)", raw)
  if (s ~ /(^|[;&|({!]|[ \t])read[ \t]([^;|&]*[ \t])?-[A-Za-z]*t[ \t]*[0-9]*[.][0-9]/) hit(file, n, "read -t with a fraction (bash 4.0)", raw)
  if (s ~ /shopt[ \t][^;|&]*(globstar|lastpipe|autocd|checkjobs|direxpand|dirspell|globasciiranges|inherit_errexit|localvar_inherit|localvar_unset|assoc_expand_once|patsub_replacement|varredir_close)/) hit(file, n, "a shopt option bash 3.2 does not have", raw)
  if (s ~ /printf[^;|&]*%[(][^)]*[)]T/) hit(file, n, "printf %(...)T (bash 4.2)", raw)
  if (s ~ /[{]-?[0-9]+[.][.]-?[0-9]+[.][.]-?[0-9]+[}]/) hit(file, n, "{a..b..step} brace step (bash 4.0)", raw)
  if (s ~ /[{]-?0[0-9]+[.][.]-?[0-9]+[}]/) hit(file, n, "{01..10} zero-padded brace range (bash 4.0)", raw)
  if (s ~ /(;;&|[^;&];&)([ \t]|$)/) hit(file, n, ";& / ;;& case fall-through (bash 4.0)", raw)
}
function flush(   i) { for (i = 1; i <= nbody; i++) check(bodyfile, bodyline[i], bodytext[i], 0); nbody = 0 }
FNR == 1 { if (nbody) flush(); delim = ""; nq = 0 }
{
  if (delim != "") {
    line = $0
    if (dash) sub(/^\t+/, "", line)
    if (line == delim) {
      nbody = 0; delim = ""
      if (nq > 0) {
        delim = q[1]; dash = qd[1]; quoted = qq[1]
        for (i = 1; i < nq; i++) { q[i] = q[i + 1]; qd[i] = qd[i + 1]; qq[i] = qq[i + 1] }
        nq--
      }
      next
    }
    if (!quoted) { check(FILENAME, FNR, $0, 1); next }
    bodyfile = FILENAME; nbody++; bodyline[nbody] = FNR; bodytext[nbody] = $0
    next
  }
  check(FILENAME, FNR, $0, 0)
  if ($0 ~ /^[ \t]*#/) next
  rest = $0
  sub(/[ \t]#.*$/, "", rest)
  seen = ""
  while (match(rest, /<<-?[ \t]*(['"]|\\)?[A-Za-z_][A-Za-z0-9_]*/)) {
    before = seen substr(rest, 1, RSTART - 1); op = substr(rest, RSTART, RLENGTH)
    seen = before op; rest = substr(rest, RSTART + RLENGTH)
    if (before ~ /<$/) continue
    # A shift inside $(( )) or (( )) is not a heredoc.
    opened = gsub(/[(][(]/, "&", before); closed = gsub(/[)][)]/, "&", before)
    if (opened > closed) continue
    d = op; sub(/^<<-?[ \t]*/, "", d)
    isq = (d ~ /^['"\\]/); gsub(/['"\\]/, "", d)
    isdash = (op ~ /^<<-/)
    if (delim == "") { delim = d; dash = isdash; quoted = isq; nbody = 0 }
    else { nq++; q[nq] = d; qd[nq] = isdash; qq[nq] = isq }
  }
}
END { if (nbody) flush() }
AWK
  : >"$work/bash4"
  if [ -s "$work/check" ]; then
    tr '\n' '\0' <"$work/check" | xargs -0 awk -f "$work/bash4.awk" >"$work/bash4"
  fi
  if [ -s "$work/bash4" ]; then
    while IFS= read -r found; do
      file="${found%%:*}"
      rest="${found#*:}"
      echo "::error file=$file,line=${rest%%:*}::${rest#*: }" >&2
    done <"$work/bash4"
    echo "Each line above fails when a Mac job runs it: macOS /bin/bash is 3.2. Rewrite it for bash 3.2 (a while-read" >&2
    echo "loop for mapfile, tr for a case change, 2>&1 | for |&). A script no Mac runs: a line '# bash32-parse: skip" >&2
    echo "(WHY)'; a line only Linux reaches: end it with '# bash32-parse: ok (WHY)'." >&2
    failed=1
  fi
fi

if [ "$parse" = 1 ]; then
  echo "Parsed $checked script(s)"
else
  echo "Checked $checked script(s), not parsed (--no-parse)"
fi
if [ "$checked" -eq 0 ]; then
  echo "::error::no script to check under $ROOT_DIR" >&2
  exit 1
fi
exit "$failed"
