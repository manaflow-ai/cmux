#!/usr/bin/env bash
# Check shell scripts against the macOS /bin/bash (3.2) before a job runs them.
#
# Usage: scripts/ci/check-bash32-parse.sh [--no-parse] [FILE ...]
#        scripts/ci/check-bash32-parse.sh --every [--no-parse]
#
# Default (the nightly's and stable's signing steps): parses every scripts/ci/**/*.sh and scripts/measure/*.sh file,
# and every scripts/**.sh path that a scripts/ci file or a FILE (a workflow) mentions; a script named for the Mac
# must not call mapfile or readarray.
#
# --every (the bash 3.2 guard: signing-keychain-macos.yml's bash32-syntax job and the step table's bash32-scripts
# step): every tracked *.sh file as staged in Git, before ci-stable or a setup step can replace it. Each must
# parse, and must use nothing bash 3.2 lacks (the awk program below: mapfile, readarray, declare -A, ${x,,}, |&, &>>,
# wait -n, ...): those parse under 3.2 and fail only when the line runs. A tracked script missing from disk (a sparse
# checkout) fails the check, since passing without it says nothing. Not read: a script whose #! names zsh, ksh or
# fish; web/services/vms/images (the Linux VM images: a line added there rebakes the devbox image); and code inside a
# workflow's or composite action's `run:` block (a known gap: most run on Linux, and a run: block's runner is an
# expression this check cannot evaluate).
# Why not by default: the nightly signs with this file from its own commit but checks the build's tree, which can be
# older (nightly.yml "Parse signing and notarize scripts"), and an older tree has no skip lines.
#
# Each $( ... ) body is parsed too, as bash 3.2 parses it when it runs (scripts/ci/bash32_comsub_check.py): `-n` alone
# passes a case pattern with no leading paren inside $( ), which macOS /bin/bash then refuses (cmux#78446).
# --no-parse leaves the parse out (a Linux runner with no bash 3.2; CMUX_PARSE_BASH picks the bash that parses).
# Exits 1 and names each file (and line) that fails.
#
# A script that never runs under macOS /bin/bash (a Linux-only job or host) or needs bash 4 on purpose says
# so on a line of its own, and is skipped:
#   # bash32-parse: skip (WHY)
# A line only Linux reaches (behind /proc, flock or a Linux runner's variable) ends with `# bash32-parse: ok (WHY)`.
# A script that needs bash 4 and may be started on a Mac also checks BASH_VERSINFO and says what to run instead.
#
# Why: bash 3.2 rejects some scripts that bash 5 (Linux CI) accepts, and when a script has an EXIT trap, bash 3.2
# exits 0 on that parse error. nightly-next runs 39014131817 and 39014922771 "notarized" without a staple that way,
# and only the syspolicy gate stopped them. A bash 4 builtin parses and then fails: cmux#68321 put mapfile in
# scripts/ci/ios_fast_verdict.sh, and from then on the ios-fast job reran no failed kit case on a Mac (run
# 46529920060: "mapfile: command not found"). This check read mapfile then only in scripts named for the Mac, and
# its job skips a feat-cmux-next pull request. A check that follows script names misses a script one names through
# $SCRIPT_DIR or `source`, and goes red on the pull request that only mentions another (cmux#71998's review): so
# --every reads them all.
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
SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="${CMUX_PARSE_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
cd "$ROOT_DIR"

bash_ver=""
if [ "$parse" = 1 ]; then
  bash_ver="$("$PARSE_BASH" -c 'echo "$BASH_VERSION"')"
fi
if [ "$every" = 1 ] && [ $# -gt 0 ]; then
  if [ "$parse" = 1 ]; then
    echo "Parsing with $PARSE_BASH: $bash_ver"
  fi
  echo "::error::--every reads every tracked shell script and takes no FILE" >&2
  exit 2
fi
bash32_prism="$SELF_DIR/bash32_parse_prism_cache.py"
if [ "$every" = 1 ] && [ -f "$bash32_prism" ] && command -v python3 >/dev/null 2>&1; then
  if python3 -I "$bash32_prism" check --root "$ROOT_DIR" --script "$SELF_DIR/check-bash32-parse.sh" --comsub "$SELF_DIR/bash32_comsub_check.py" --parse "$parse" --bash-version "$bash_ver"; then
    exit 0
  fi
fi
if [ "$parse" = 1 ]; then
  echo "Parsing with $PARSE_BASH: $bash_ver"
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
if [ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" = true ]; then in_git=1; fi

if [ "$every" = 0 ]; then
  {
    if [ -d scripts/ci ]; then
      if [ "$in_git" = 1 ]; then git ls-files 'scripts/ci/*.sh' 'scripts/ci/**/*.sh'
      else find scripts/ci -type f -name '*.sh' -print; fi
      # Scripts that scripts/ci calls by path (for example scripts/verify-app-bundle-channel-metadata.sh from
      # notarize-nightly-dmg.sh).
      if command -v rg >/dev/null 2>&1; then
        rg --no-config --no-ignore --hidden --no-filename -o -e 'scripts/[A-Za-z0-9_./-]+\.sh' -- scripts/ci || true
      else
        grep -rhoE 'scripts/[A-Za-z0-9_./-]+\.sh' scripts/ci || true
      fi
    fi
    # scripts/measure runs on fleet Macs under /bin/bash 3.2 too (cmux-ci steps).
    if [ -d scripts/measure ]; then
      if [ "$in_git" = 1 ]; then git ls-files 'scripts/measure/*.sh'
      else find scripts/measure -type f -name '*.sh' -print; fi
    fi
    for file in "$@"; do grep -oE 'scripts/[A-Za-z0-9_./-]+\.sh' "$file" || true; done
  } | LC_ALL=C sort -u >"$work/scripts"
else
  if [ "$in_git" != 1 ]; then
    echo "::error::--every requires a Git worktree to check tracked shell scripts under $ROOT_DIR" >&2
    exit 1
  fi
  # Regular files only. A symlink's target is checked under its own name.
  git -c core.quotePath=false ls-files -s -- '*.sh' | awk -F'\t' '$1 ~ /^100/ { print $2 }' | LC_ALL=C sort -u >"$work/scripts"
fi

# On disk (a workflow can name a script only another branch has, and a sparse checkout leaves some out; the step
# that runs it fails on its own) and not marked as never run under macOS /bin/bash.
python3 -I -c '
import os, sys
src, dst_present, dst_missing = sys.argv[1], sys.argv[2], sys.argv[3]
present, missing = [], []
with open(src, encoding="utf-8") as fh:
    for raw in fh:
        s = raw.rstrip("\n")
        if not s:
            continue
        if os.path.isfile(s):
            present.append(s + "\n")
        else:
            missing.append(s + "\n")
with open(dst_present, "w", encoding="utf-8") as fh:
    fh.writelines(present)
with open(dst_missing, "w", encoding="utf-8") as fh:
    fh.writelines(missing)
' "$work/scripts" "$work/present" "$work/missing"

# Keep the sparse-checkout check above against the real worktree. The ci-stable artifact can overwrite a tracked
# script after checkout (cmux#80859), so read skip markers, syntax and bash 4 features from one private index copy.
if [ "$every" = 1 ] && [ -s "$work/present" ]; then
  work="$(cd "$work" && pwd)"
  prefix="$(git rev-parse --show-prefix)"
  git checkout-index --prefix="$work/index/" --stdin <"$work/present"
  cd "$work/index/$prefix"
fi

: >"$work/skips"
if [ -s "$work/present" ]; then
  tr '\n' '\0' <"$work/present" | xargs -0 grep -m1 -HE '^# bash32-parse: skip \(.+\)' -- >"$work/skips" || true
  # Not bash: a #! that names zsh, ksh or fish. Not run under macOS bash: the Linux VM images.
  python3 -I -c '
import sys
for raw in open(sys.argv[1], encoding="utf-8"):
    s = raw.rstrip("\n")
    if not s:
        continue
    if s.startswith("web/services/vms/images/"):
        print(f"{s}:(the Linux VM images; a line added here rebakes the devbox image)")
        continue
    try:
        with open(s, "r", encoding="utf-8", errors="replace") as f:
            first = f.readline().rstrip("\r\n")
    except OSError:
        continue
    if first.startswith("#!") and any(sh in first for sh in ("zsh", "ksh", "fish")):
        tok = first.split()[0] if first.split() else first
        print(f"{s}:(not bash: {tok})")
' "$work/present" >>"$work/skips"
fi
while IFS= read -r skip; do
  echo "Skipped ${skip%%:*}: ${skip#*:}"
done <"$work/skips"
cut -d: -f1 "$work/skips" | LC_ALL=C sort -u >"$work/skipped"
LC_ALL=C sort -u "$work/present" | LC_ALL=C comm -23 - "$work/skipped" >"$work/check"

failed=0
checked=0
if [ "$every" = 1 ] && [ -s "$work/missing" ]; then
  echo "::error::$(wc -l <"$work/missing" | tr -d ' ') tracked shell script(s) are not on disk (a sparse checkout?), and a check without them passes without reading them:" >&2
  head -n 20 "$work/missing" | sed 's/^/  /' >&2
  failed=1
fi
while IFS= read -r script; do
  checked=$((checked + 1))
  # bash 4 builtins parse under 3.2 but fail when run (exit 127): the kit's simulator step died on mapfile from
  # #60888 on. A script named for the Mac runs on its /bin/bash. (--every reads every script for more, below.)
  if [ "$every" = 0 ]; then
    case "$script" in
      *mac*|*Mac*)
        if grep -nE '^[[:space:]]*(mapfile|readarray)[[:space:]]' "$script" >&2; then
          echo "::error file=$script::uses mapfile/readarray, which macOS /bin/bash 3.2 does not have ($script)" >&2
          failed=1
        fi
        ;;
    esac
  fi
done <"$work/check"

# Run `bash -n` and the $( ... ) body parse in parallel across workers (with --check-syntax): parsing ~1,500 scripts
# serially took 66-77 s on macOS builders. `bash -n` never parses a $( ... ) body: bash 3.2 parses it again only when
# it runs, and that parse ends a bare case pattern (`arm64|aarch64)`) or misreads a heredoc with an apostrophe
# (cmux#78446). bash32_comsub_check.py has the bash under test parse both `-n` and every body, with nothing run.
parse_pid=""
if [ "$parse" = 1 ] && [ -s "$work/check" ]; then
  python3 -I "$SELF_DIR/bash32_comsub_check.py" --bash "$PARSE_BASH" --check-syntax --files-from "$work/check" &
  parse_pid=$!
fi

if [ "$every" = 1 ]; then
  # What bash 3.2 lacks, each named with the bash that added it. A comment, a line marked `# bash32-parse: ok (WHY)`
  # and the body of a quoted heredoc (<<'X': data, such as a Python program) are not read; an unquoted heredoc's
  # body is read for expansions only; a heredoc fed to bash or sh (`bash <<'X'`, `bash -s <<X`) is code. A heredoc
  # that never ends (a `<<` misread) is read as code after all. The |&, &>> and printf rules ignore quoted text
  # (`echo "use 2>&1 | for |&"`); a `bash -c '...'` string is code.
  cat >"$work/bash4.awk" <<'AWK'
function hit(file, n, what, raw,   t) {
  t = raw; sub(/^[ \t]+/, "", t)
  printf "%s:%d: %s: %s\n", file, n, what, t
}
# mask(LINE): LINE with the text inside quotes blanked (same length) and a comment cut off. Quote state carries from
# line to line (a single-quoted awk or Python program, a "$(awk '...')" over several lines): insq and indq, and dqsub
# counts the $( ... ) opened inside double quotes, whose own quoting starts afresh, with pdepth its open parens.
function mask(line,   out, i, c, n) {
  if (!insq && !indq && !dqsub && line !~ /['"\\#]/) return line
  out = ""; n = length(line)
  for (i = 1; i <= n; i++) {
    c = substr(line, i, 1)
    if (insq) { if (c == "'") { insq = 0; out = out c } else out = out " "; continue }
    if (indq) {
      if (c == "\\") { out = out "  "; i++; continue }
      if (c == "$" && substr(line, i + 1, 1) == "(" && substr(line, i + 2, 1) != "(") {
        indq = 0; dqsub++; pd[dqsub] = 0; out = out "$("; i++; continue
      }
      if (c == "\"") { indq = 0; out = out c } else out = out " "
      continue
    }
    if (c == "\\") { out = out substr(line, i, 2); i++; continue }
    if (c == "$" && substr(line, i + 1, 1) == "'") {
      # $'...': ANSI-C quoting, where \' does not end it.
      out = out "$'"; i += 2
      while (i <= n && substr(line, i, 1) != "'") { if (substr(line, i, 1) == "\\") { out = out " "; i++ } out = out " "; i++ }
      if (i <= n) out = out "'"
      continue
    }
    if (c == "'") { insq = 1; out = out c; continue }
    if (c == "\"") { indq = 1; out = out c; continue }
    if (dqsub && c == "(") pd[dqsub]++
    if (dqsub && c == ")") {
      if (pd[dqsub] > 0) pd[dqsub]--
      else { dqsub--; indq = 1; out = out c; continue }
    }
    if (c == "#" && (i == 1 || substr(line, i - 1, 1) ~ /[ \t;&|(]/)) break
    out = out c
  }
  return out
}
function check(file, n, raw, q, body,   s, e) {
  if (raw ~ /#[ \t]*bash32-parse:[ \t]*ok[ \t]*[(][^)]+[)]/) return
  if (raw ~ /^[ \t]*#/) return
  s = raw
  sub(/[ \t]#.*$/, "", s)
  # e: s without escaped dollars (`\$EPOCHREALTIME` in an unquoted heredoc is text, not an expansion).
  e = s
  gsub(/\\[$]/, "", e)
  # Expansions: these work in an unquoted heredoc's body too. NAME is a variable, a positional ($1) or $@ / $*.
  if (e ~ /[$][{]([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*])([[][^]]*[]])?[,^]/) hit(file, n, "${var,,} / ${var^^} case change (bash 4.0)", raw)
  if (e ~ /[$][{]([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*])([[][^]]*[]])?@[QEPAaKkUuL][}]/) hit(file, n, "${var@Q} transformation (bash 4.4)", raw)
  if (e ~ /[$][{]#?[A-Za-z_][A-Za-z0-9_]*[[]-[0-9]/) hit(file, n, "negative array index ${a[-1]} (bash 4.3)", raw)
  if (e ~ /[$][{]([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*])([[][^]]*[]])?:[^:}+=?-][^:}]*:[ \t]*-/) hit(file, n, "negative substring length ${x:0:-1} (bash 4.2)", raw)
  if (e ~ /[$](EPOCHSECONDS|EPOCHREALTIME|BASHPID|SRANDOM|BASH_ARGV0)([^A-Za-z0-9_]|$)/ || e ~ /[$][{](EPOCHSECONDS|EPOCHREALTIME|BASHPID|SRANDOM|BASH_ARGV0)[}]/) hit(file, n, "a variable bash 3.2 does not set ($EPOCHSECONDS, $BASHPID, ...)", raw)
  if (body) return
  # Commands and syntax.
  # bash 3.2 reads a $( ) to its first unquoted `)`, so a case pattern without its optional `(` ends the substitution
  # there; `bash -n` passes, and the line fails only when it runs (gh_budget_wait.sh's job_deadline, nightly run
  # 48347851786: "command substitution: line 162: syntax error", then "l: unbound variable").
  if (caseinsub(q)) hit(file, n, "a case pattern without its ( inside $( ) (bash 3.2 ends the substitution at its ); write (pattern))", raw)
  # A command word: at the start, after ; & | ( { ! $( or a keyword, after `builtin` or `command`, after VAR=value
  # prefixes (IFS= mapfile), or first in a `bash -c '...'` string.
  if (s ~ /(^|[;&|({!]|[$][(]|(^|[^A-Za-z0-9_-])(then|do|else|if|elif|while|until|time|builtin|command)[ \t]|-c[ \t]+['"])[ \t]*([A-Za-z_][A-Za-z0-9_]*=[^ \t;]*[ \t]+)*(mapfile|readarray|coproc)([ \t]|$)/) hit(file, n, "mapfile / readarray / coproc (bash 4.0)", raw)
  if (s ~ /(^|[;&|({ \t])(declare|typeset|local|readonly)[ \t]+-[A-Za-z]*[Aglnu]/) hit(file, n, "declare -A / -g / -n / -l / -u (bash 4.0 to 4.3)", raw)
  if (s ~ /(^|[;&|({ \t])local[ \t]+-([ \t;]|$)/) hit(file, n, "local - (bash 4.4)", raw)
  if (s ~ /(^|[;&|({ \t])[A-Za-z_][A-Za-z0-9_]*[[]-[0-9]+[]][+]?=/) hit(file, n, "negative array index a[-1]=x (bash 4.3)", raw)
  if (q ~ /(^|[^|])[|]&/) hit(file, n, "|& (bash 4.0)", raw)
  if (q ~ /&>>/) hit(file, n, "&>> (bash 4.0)", raw)
  if (s ~ /(^|[ \t])[{][A-Za-z_][A-Za-z0-9_]*[}](<|>)/) hit(file, n, "{fd}> named descriptor (bash 4.1)", raw)
  if (s ~ /(^|[;&|({!]|[ \t])wait[ \t]+-[A-Za-z]*[nfp]/) hit(file, n, "wait -n / -f / -p (bash 4.3)", raw)
  if (s ~ /([[][[]?|(^|[^A-Za-z0-9_-])test)[ \t]+(![ \t]+)?-v[ \t]/ || s ~ /[[][[][^]]*(&&|[|][|]|!)[ \t]+-v[ \t]+[A-Za-z_]/) hit(file, n, "test -v (bash 4.2)", raw)
  if (s ~ /(^|[;&|({!]|[ \t])read[ \t]([^;|&]*[ \t])?-[A-Za-z]*t[ \t]*[0-9]*[.][0-9]/) hit(file, n, "read -t with a fraction (bash 4.0)", raw)
  if (s ~ /(^|[;&|({!]|[ \t])read[ \t]([^;|&]*[ \t])?-[A-Za-z]*N([ \t0-9]|$)/) hit(file, n, "read -N (bash 4.1)", raw)
  if (s ~ /shopt[ \t][^;|&]*(globstar|lastpipe|autocd|checkjobs|direxpand|dirspell|globasciiranges|inherit_errexit|localvar_inherit|localvar_unset|assoc_expand_once|patsub_replacement|varredir_close)/) hit(file, n, "a shopt option bash 3.2 does not have", raw)
  if (q ~ /(^|[;&|({!]|[ \t])printf([ \t]|$)/ && s ~ /printf[^;|&]*%[(][^)]*[)]T/) hit(file, n, "printf %(...)T (bash 4.2)", raw)
  if (s ~ /[{]-?[0-9]+[.][.]-?[0-9]+[.][.]-?[0-9]+[}]/) hit(file, n, "{a..b..step} brace step (bash 4.0)", raw)
  if (s ~ /[{]-?0[0-9]+[.][.]-?[0-9]+[}]/) hit(file, n, "{01..10} zero-padded brace range (bash 4.0)", raw)
  if (s ~ /(;;&|[^;&];&)([ \t]|$)/) hit(file, n, ";& / ;;& case fall-through (bash 4.0)", raw)
}
# caseinsub(Q): Q (a masked line) has a `case ... in` inside an open $( ) with a pattern that does not start with `(`.
# One line only: a $( ) spread over lines is not read.
function caseinsub(q,   rest, off, pre, d, tail) {
  rest = q; off = 0
  while (match(rest, /(^|[;&|({ \t])case[ \t]+[^;]*[ \t]in([ \t]|$)/)) {
    pre = substr(q, 1, off + RSTART)
    tail = substr(rest, RSTART + RLENGTH)
    off += RSTART + RLENGTH - 1; rest = tail
    d = gsub(/[$][(]/, "&", pre) - gsub(/[)]/, "&", pre)
    if (d <= 0) continue
    sub(/(^|[; \t])esac([; \t)]|$).*$/, "", tail)
    if (tail ~ /^[ \t]*[^( \t]/ || tail ~ /;;[ \t]*[^( \t;]/) return 1
  }
  return 0
}
function flush(   i) { for (i = 1; i <= nbody; i++) check(bodyfile, bodyline[i], bodytext[i], bodymask(bodytext[i]), 0); nbody = 0 }
# A heredoc body's own quotes, with no state carried from the script around it.
function bodymask(line,   s1, s2, s3, m) {
  s1 = insq; s2 = indq; s3 = dqsub; insq = 0; indq = 0; dqsub = 0
  m = mask(line); insq = s1; indq = s2; dqsub = s3; return m
}
FNR == 1 { if (nbody) flush(); delim = ""; nq = 0; insq = 0; indq = 0; dqsub = 0 }
{
  if (delim != "") {
    line = $0
    if (dash) sub(/^\t+/, "", line)
    if (line == delim) {
      nbody = 0; delim = ""
      if (nq > 0) {
        delim = hq[1]; dash = qd[1]; quoted = qq[1]; code = qc[1]
        for (i = 1; i < nq; i++) { hq[i] = hq[i + 1]; qd[i] = qd[i + 1]; qq[i] = qq[i + 1]; qc[i] = qc[i + 1] }
        nq--
      }
      next
    }
    if (code) { check(FILENAME, FNR, $0, bodymask($0), 0); next }
    if (!quoted) { check(FILENAME, FNR, $0, bodymask($0), 1); next }
    bodyfile = FILENAME; nbody++; bodyline[nbody] = FNR; bodytext[nbody] = $0
    next
  }
  m = mask($0)
  check(FILENAME, FNR, $0, m, 0)
  if ($0 ~ /^[ \t]*#/) next
  rest = substr($0, 1, length(m))
  seen = ""; off = 0
  while (match(rest, /<<-?[ \t]*(['"]|\\)?[A-Za-z_][A-Za-z0-9_]*/)) {
    pos = off + RSTART
    before = seen substr(rest, 1, RSTART - 1); op = substr(rest, RSTART, RLENGTH)
    seen = before op; rest = substr(rest, RSTART + RLENGTH); off = pos + RLENGTH - 1
    if (before ~ /<$/) continue
    # A `<<` inside quotes (an awk program, an echo) starts no heredoc.
    if (substr(m, pos, 2) != "<<") continue
    # A shift inside $(( )) or (( )) is not a heredoc.
    opened = gsub(/[(][(]/, "&", before); closed = gsub(/[)][)]/, "&", before)
    if (opened > closed) continue
    d = op; sub(/^<<-?[ \t]*/, "", d)
    isq = (d ~ /^['"\\]/); gsub(/['"\\]/, "", d)
    isdash = (op ~ /^<<-/)
    # Fed to bash or sh (`bash <<'X'`, `bash -euo pipefail <<X`, `bash -s -- a <<X`): the body is a script.
    isc = (before ~ /(^|[^A-Za-z0-9_.\/-])(bash|sh)([ \t]+-[-A-Za-z]+)*[ \t]*$/ || before ~ /(^|[^A-Za-z0-9_.\/-])(bash|sh)[ \t]+(-[A-Za-z]+[ \t]+)*-s([ \t][^|;&]*)?$/)
    if (delim == "") { delim = d; dash = isdash; quoted = isq; code = isc; nbody = 0 }
    else { nq++; hq[nq] = d; qd[nq] = isdash; qq[nq] = isq; qc[nq] = isc }
  }
}
END { if (nbody) flush() }
AWK
  : >"$work/bash4"
  if [ -s "$work/check" ]; then
    n_files="$(wc -l <"$work/check" | tr -d ' ')"
    n_jobs="$(python3 -I "$SELF_DIR/ci_process_tree.py" 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || echo 4)"
    if [[ "${CMUX_CI_CPU_BUDGET:-}" =~ ^[1-9][0-9]*$ ]] && [ "$CMUX_CI_CPU_BUDGET" -lt "$n_jobs" ]; then
      n_jobs="$CMUX_CI_CPU_BUDGET"
    fi
    [ "$n_jobs" -gt 8 ] && n_jobs=8
    if [ "$n_files" -ge 100 ] && [ "$n_jobs" -gt 1 ]; then
      chunk_lines=$(( (n_files + n_jobs - 1) / n_jobs ))
      mkdir -p "$work/chunks" "$work/bash4_parts"
      split -l "$chunk_lines" "$work/check" "$work/chunks/part."
      awk_pids=""
      idx=0
      for part in "$work/chunks"/part.*; do
        [ -f "$part" ] || continue
        idx=$((idx + 1))
        (tr '\n' '\0' <"$part" | xargs -0 awk -f "$work/bash4.awk" >"$work/bash4_parts/$idx") &
        awk_pids="$awk_pids $!"
      done
      for pid in $awk_pids; do
        wait "$pid" || failed=1
      done
      cat "$work/bash4_parts"/* >"$work/bash4"
    else
      tr '\n' '\0' <"$work/check" | xargs -0 awk -f "$work/bash4.awk" >"$work/bash4"
    fi
  fi
  if [ -s "$work/bash4" ]; then
    while IFS= read -r found; do
      file="${found%%:*}"
      rest="${found#*:}"
      # Actions strips annotation metadata from the text log.
      echo "::error file=$file,line=${rest%%:*}::${rest#*: } ($file:${rest%%:*})" >&2
    done <"$work/bash4"
    echo "Each line above fails when a Mac job runs it: macOS /bin/bash is 3.2. Rewrite it for bash 3.2 (a while-read" >&2
    echo "loop for mapfile, tr for a case change, 2>&1 | for |&). A script no Mac runs: a line '# bash32-parse: skip" >&2
    echo "(WHY)'; a line only Linux reaches: end it with '# bash32-parse: ok (WHY)'." >&2
    failed=1
  fi
fi

if [ -n "$parse_pid" ]; then
  if ! wait "$parse_pid"; then
    failed=1
  fi
fi

if [ "$parse" = 1 ]; then
  summary_line="Parsed $checked script(s)"
else
  summary_line="Checked $checked script(s), not parsed (--no-parse)"
fi
echo "$summary_line"
if [ "$checked" -eq 0 ]; then
  echo "::error::no script to check under $ROOT_DIR" >&2
  exit 1
fi
if [ "$every" = 1 ] && [ "$failed" -eq 0 ] && [ -f "$bash32_prism" ] && command -v python3 >/dev/null 2>&1; then
  {
    if [ "$parse" = 1 ]; then
      echo "Parsing with $PARSE_BASH: $bash_ver"
    fi
    while IFS= read -r skip; do
      echo "Skipped ${skip%%:*}: ${skip#*:}"
    done <"$work/skips"
    echo "$summary_line"
  } >"$work/ac_stdout"
  python3 -I "$bash32_prism" put --root "$ROOT_DIR" --script "$SELF_DIR/check-bash32-parse.sh" --comsub "$SELF_DIR/bash32_comsub_check.py" --parse "$parse" --bash-version "$bash_ver" --stdout-file "$work/ac_stdout" >/dev/null 2>&1 || true
fi
exit "$failed"

