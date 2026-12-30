#!/usr/bin/env bash
# Every way the cmux-next web bundles can break, run at once on a few cores, failing with file:line.
#
#   scripts/ci/web-bundle-matrix.sh [--jobs N] [--out DIR] [--no-install] [--skip JOB]... [--list]
#
# Why: 2026-11-26 and -27 the nightly died for hours at "Build the web bundles (cmux-next)" on a duplicate
# `layoutGeometry` import in VirtualTranscript.tsx: two pull requests each added the import, each was green
# alone, and nothing built the merged tree's bundles before the nightly did. Seven lanes opened a fix.
# Leo: "you guys can think of every possible way bundles can break and just run all that stuff in parallel
# or some stuff on a couple cores".
#
# It is a build check of what ships, not a policy: it runs the nightly's own builders (every one
# scripts/cmux-next/build-web-bundles.sh runs) into a scratch directory, and beside them the checks that
# say a bundle will not build or will not load:
#   bundle:agent-pane, bundle:pages, bundle:agent-activity, bundle:webviews-app   the four esbuild/Vite builds,
#                       react-compiler plugin (a compile error fails the build) and CSS/asset resolution included
#   inspector           the Chief memory inspector page (build output, RFD 0048) builds from its sources
#   typecheck           the type errors that redeclare a name in shipped code (scripts/ci/web_bundle_typecheck.py, from `vp check`);
#                       the rest stays `bun run typecheck`'s
#   lint-redeclare      oxlint no-redeclare on src/ (webviews/scripts/lint/bundle-breakers.json)
#   router-security     the pinned TanStack Router build the app ships (verify-tanstack-router-security.mjs)
#   store-packages      the App Store packages the app bundles copy in (sync-app-runtime.sh --store, as every in-tree build runs it)
# After one serial prelude (bun install, page strings, protocol codegen) the jobs run N at a time (default 3,
# CMUX_WEB_MATRIX_JOBS). The first red stops the rest; its log's first error is printed as FILE:LINE.
#
# Exit 0 green, 1 red (the failing job, FILE:LINE and message on stderr, and in OUT/failure.tsv:
# job TAB file TAB line TAB message), 2 usage or a missing tool, 3 the prelude could not run (no verdict).
# Needs bun and node on PATH, as the builders do.
set -uo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
if [ -n "${CMUX_WEB_MATRIX_JOBS:-}" ]; then
  JOBS="$CMUX_WEB_MATRIX_JOBS"
else
  _cpus="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  if [ "${_cpus:-4}" -ge 6 ] 2>/dev/null; then JOBS=4; else JOBS=3; fi
fi
OUT=""
INSTALL=1
LIST=0
SKIP=" "
NO_PRISM_CACHE="${CMUX_WEB_MATRIX_NO_PRISM_CACHE:-0}"
while [ $# -gt 0 ]; do
  case "$1" in
    --jobs) JOBS="${2:-}"; shift ;;
    --out) OUT="${2:-}"; shift ;;
    --no-install) INSTALL=0 ;;
    --no-prism-cache) NO_PRISM_CACHE=1 ;;
    --list) LIST=1 ;;
    --skip) SKIP="$SKIP${2:-} "; shift ;;
    -h|--help) sed -n '2,/^set -uo pipefail$/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "usage: $0 [--jobs N] [--out DIR] [--no-install] [--no-prism-cache] [--skip JOB]... [--list]" >&2; exit 2 ;;
  esac
  shift
done
case "$JOBS" in ''|*[!0-9]*|0) echo "error: --jobs wants a positive number, got '$JOBS'" >&2; exit 2 ;; esac

# Cheap checks first, so a red they find comes back in seconds; then the builds, longest first. Commands run from the repository root.
W='cd webviews && export PATH="$PWD/node_modules/.bin:$PATH" &&'
JOB_NAMES=(lint-redeclare router-security store-packages inspector typecheck bundle:agent-pane bundle:pages bundle:webviews-app bundle:agent-activity)
JOB_CMDS=(
  "$W vp lint --config scripts/lint/bundle-breakers.json src"
  "$W node scripts/verify-tanstack-router-security.mjs"
  '[ ! -f scripts/cmux-next/sync-app-runtime.sh ] || scripts/cmux-next/sync-app-runtime.sh --store'
  'scripts/cmux-next/build-optchat-inspector-web.sh --check'
  "$W python3 -I ../scripts/ci/web_bundle_typecheck.py"
  'scripts/cmux-next/build-agent-pane-web.sh --out "$OUT/bundles/agent-pane"'
  'scripts/cmux-next/build-pages-web.sh --out "$OUT/bundles/pages"'
  'scripts/build-webviews-app.sh --skip-checks --out "$OUT/bundles/webviews-app"'
  'scripts/cmux-next/build-agent-activity-web.sh --out "$OUT/bundles/agent-activity"'
)

if [ "$SKIP" != " " ]; then
  keep_names=(); keep_cmds=()
  for i in "${!JOB_NAMES[@]}"; do
    case "$SKIP" in *" ${JOB_NAMES[$i]} "*) continue ;; esac
    keep_names+=("${JOB_NAMES[$i]}"); keep_cmds+=("${JOB_CMDS[$i]}")
  done
  JOB_NAMES=("${keep_names[@]}"); JOB_CMDS=("${keep_cmds[@]}")
fi

if [ "$LIST" = 1 ]; then
  for i in "${!JOB_NAMES[@]}"; do printf '%s\t%s\n' "${JOB_NAMES[$i]}" "${JOB_CMDS[$i]}"; done
  exit 0
fi

command -v bun >/dev/null 2>&1 || { echo "error: the web bundle matrix needs bun (webviews/package.json pins it)" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "error: the web bundle matrix needs node 22.18 or newer" >&2; exit 2; }
# A scratch OUT this script made (no --out) goes on green: nothing reads its bundles or logs after, and kept, each
# run left 40-50 MB in the session TMPDIR until the session was swept (2026-11-29: five
# web-bundle-matrix.* in one session on a lane VM). A red keeps it: the log path it prints is the next read.
# CMUX_WEB_MATRIX_KEEP_OUT=1 keeps a green one too.
MADE_OUT=0
[ -n "$OUT" ] || { OUT="$(mktemp -d "${TMPDIR:-/tmp}/web-bundle-matrix.XXXXXX")"; MADE_OUT=1; }
mkdir -p "$OUT/logs" "$OUT/bundles"
export OUT
cd "$ROOT"
started="$(date +%s)"

# Fail-open cross-commit prismd L1 AC check (1-RTT POST /v1/ac/has) BEFORE the serial prelude
# (bun install, gen-strings, protocol:codegen) and parallel job execution.
PRISM_SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
PRISM_HELPER="$PRISM_SCRIPT_DIR/web_bundle_matrix_prism_cache.py"
PRISM_STATE="$OUT/logs/prism-state.json"
PRISM_HITS_FILE="$OUT/logs/prism-hits.txt"
PRISM_HITS=" "
PRISM_HIT_COUNT=0
: > "$PRISM_HITS_FILE"
if [ "$NO_PRISM_CACHE" != 1 ] && [ "${CMUX_PRISMD_DISABLE:-0}" != 1 ] && [ -f "$PRISM_HELPER" ] && [ "${#JOB_NAMES[@]}" -gt 0 ]; then
  _prism_args=(--repo "$ROOT" --state "$PRISM_STATE" --hits-out "$PRISM_HITS_FILE")
  if [ "$MADE_OUT" = 1 ] && [ "${CMUX_WEB_MATRIX_KEEP_OUT:-0}" = 0 ]; then
    _prism_args+=(--allow-bundles)
  fi
  for _pi in "${!JOB_NAMES[@]}"; do
    _prism_args+=(--job "${JOB_NAMES[$_pi]}=${JOB_CMDS[$_pi]}")
  done
  python3 -I "$PRISM_HELPER" check "${_prism_args[@]}" >/dev/null 2>&1 || : > "$PRISM_HITS_FILE"
  if [ -s "$PRISM_HITS_FILE" ]; then
    while IFS= read -r _hit_name; do
      [ -n "$_hit_name" ] || continue
      PRISM_HITS="$PRISM_HITS$_hit_name "
      PRISM_HIT_COUNT=$((PRISM_HIT_COUNT + 1))
      echo "0 0" > "$OUT/logs/${_hit_name//[:\/]/-}.status"
    done < "$PRISM_HITS_FILE"
  fi
fi
PRISM_ALL_HIT=0
if [ "$PRISM_HIT_COUNT" -eq "${#JOB_NAMES[@]}" ] && [ "$PRISM_HIT_COUNT" -gt 0 ]; then
  PRISM_ALL_HIT=1
fi

# The serial prelude: what every job reads and some would write at once (strings tables, protocol codegen).
prelude() {
  if [ "$INSTALL" = 1 ]; then
    (cd webviews && bun install --frozen-lockfile) || return 1
  fi
  if [ "$INSTALL" = 0 ] && [ "${CMUX_WEB_STRINGS_PREPARED:-0}" = 1 ]; then
    (cd webviews && bun run protocol:codegen) || return 1
  else
    local p_str p_proto rc_str=0 rc_proto=0
    (cd webviews && bun scripts/pages/gen-strings.mjs) & p_str=$!
    (cd webviews && bun run protocol:codegen) & p_proto=$!
    wait "$p_str" || rc_str=$?
    wait "$p_proto" || rc_proto=$?
    [ "$rc_str" -eq 0 ] && [ "$rc_proto" -eq 0 ]
  fi
}

# First FILE:LINE a log names, and the error line around it. esbuild and Vite print `path:line:col`, Babel
# `msg (line:col)` after the file in its message, Oxlint `,-[path:line:col]`, tsc `path(line,col)`.
FILE_RE='[A-Za-z0-9_@./+-]+\.(tsx|ts|jsx|js|mjs|cjs|css|json|html|sh|py):[0-9]+'
first_error() { # <log>: prints "file<TAB>line<TAB>message"
  local log="$1" loc file line msg
  loc="$(grep -Eo "$FILE_RE" "$log" | grep -v '^node_modules/\|/node_modules/' | head -n 1)"
  if [ -n "$loc" ]; then
    file="${loc%:*}"; line="${loc##*:}"
  else
    file=""; line=""
    # `Identifier 'x' has already been declared. (55:2)` and tsc's `path(55,2)`.
    loc="$(grep -Eo "[A-Za-z0-9_@./+-]+\.(tsx|ts|jsx|js|mjs)\([0-9]+,[0-9]+\)" "$log" | head -n 1)"
    if [ -n "$loc" ]; then file="${loc%%(*}"; line="${loc#*(}"; line="${line%%,*}"; fi
  fi
  # The message: the first line that is an error by form (Oxlint ` x rule`, esbuild `[ERROR]`, tsc/Babel/Vite `error`
  # and `has already been declared`), else the log's last line.
  msg="$(sed 's/\x1b\[[0-9;]*m//g' "$log" | grep -E '^[[:space:]]*(x |[✘×] |error|Error|\[ERROR\]|.*\[ERROR\]|.*already been declared|.*error TS[0-9]+|.*TS[0-9]{4}:)' | head -n 1 | sed 's/^[[:space:]]*//' | cut -c1-300)"
  # No error by form, and the host killed a tool: the message is the kill, never the log's last line. esbuild's
  # service dumps its goroutines when a worker is killed, and its last line, a Go stack frame ("bundler.go:1630
  # +0xd65"), read as the finding (2026-12-01, a lane VM under its memory cap).
  if [ -z "$msg" ] && grep -qE '^[[:space:]]*Killed[[:space:]]*$|^fatal error: runtime: out of memory' "$log"; then msg="Killed"; fi
  [ -n "$msg" ] || msg="$(tail -n 1 "$log" | cut -c1-300)"
  printf '%s|%s|%s\n' "$file" "$line" "$msg"
}

# The prelude runs twice at most: a runner hiccup (a registry timeout, an unwritable bun dir, an empty log) is
# not the tree's fault. Still red after the retry, it is the tree's only when the log says so: bun's frozen
# lockfile refusal, or a FILE:LINE (a codegen or strings error). Anything else exits 3 with no failure record,
# so the push workflow posts no status (unknown is never red; 2026-11-27 c9bbf76cd5 went red "in prelude"
# with an empty log and the nightly train refused it).
if [ "$PRISM_ALL_HIT" != 1 ] && ! prelude > "$OUT/logs/prelude.log" 2>&1 && ! prelude > "$OUT/logs/prelude.log" 2>&1; then
  echo "web bundle matrix: the prelude (bun install, page strings, protocol codegen) failed twice:" >&2
  tail -n 30 "$OUT/logs/prelude.log" >&2
  IFS='|' read -r file line msg < <(first_error "$OUT/logs/prelude.log")
  if grep -qiE 'lockfile had changes|frozen-lockfile|lockfile is frozen' "$OUT/logs/prelude.log"; then
    file="${file:-webviews/bun.lock}"
  fi
  if [ -z "$file" ]; then
    echo "web bundle matrix: the prelude failed on no file of the tree: could not run, no verdict" >&2
    exit 3
  fi
  printf 'prelude\t%s\t%s\t%s\n' "$file" "$line" "$msg" > "$OUT/failure.tsv"
  echo "::error file=${file},line=${line:-1},title=web bundle matrix (prelude)::$msg"
  exit 1
fi

# The prelude (or the caller, with --no-install) installed node_modules and wrote the page strings and protocol code.
# The jobs run side by side on that one node_modules, so none may install it again: webviews_install
# (scripts/cmux-next/lib/webviews-install.sh) forces `bun install --force` on a node_modules without its key, which
# unlinks every package while it relinks them. The inspector and webviews-app jobs did that beside the pane build and
# the type check, which then lost @babel's nested lru-cache ("new _lruCache" is not a constructor), happy-dom and
# @milkdown/kit (fast gates runs 48438119883, 48447095653). build-web-bundles.sh tells its builders the same way.
export CMUX_WEB_BUNDLES_PREPARED=1

set -m # one process group per job, so the first red can stop the rest
PIDS=(); RUNNING=(); NEXT=0; FAILED=""; TOTAL="${#JOB_NAMES[@]}"
SLOTS=()
# Dispatch the two longest builds (bundle:pages, bundle:agent-pane) alongside the cheap fail-fast
# checks so neither 36-38s bundle waits behind lint-redeclare/store-packages, while keeping JOB_NAMES
# order for --list and the summary table.
DISPATCH_ORDER=()
for _prio in lint-redeclare router-security bundle:pages bundle:agent-pane store-packages inspector typecheck bundle:webviews-app bundle:agent-activity; do
  for _idx in "${!JOB_NAMES[@]}"; do
    case "$PRISM_HITS" in *" ${JOB_NAMES[$_idx]} "*) continue ;; esac
    if [ "${JOB_NAMES[$_idx]}" = "$_prio" ]; then DISPATCH_ORDER+=("$_idx"); fi
  done
done
for _idx in "${!JOB_NAMES[@]}"; do
  case "$PRISM_HITS" in *" ${JOB_NAMES[$_idx]} "*) continue ;; esac
  _seen=0
  for _d in ${DISPATCH_ORDER[@]+"${DISPATCH_ORDER[@]}"}; do
    if [ "$_d" = "$_idx" ]; then _seen=1; break; fi
  done
  if [ "$_seen" = 0 ]; then DISPATCH_ORDER+=("$_idx"); fi
done
TOTAL="${#DISPATCH_ORDER[@]}"
start_job() { # <index>
  local i="$1" name="${JOB_NAMES[$1]}" log
  log="$OUT/logs/${name//[:\/]/-}.log"
  (
    cd "$ROOT" || exit 2
    s="$(date +%s)"
    # The two longest builds keep full priority; the rest run niced so they take idle cores, not theirs.
    case "$name" in
      bundle:agent-pane|bundle:pages|typecheck) nice_cmd=() ;;
      *) nice_cmd=(); [ "${CMUX_WEB_MATRIX_NICE:-10}" != 0 ] && command -v nice >/dev/null && nice_cmd=(nice -n "${CMUX_WEB_MATRIX_NICE:-10}") ;;
    esac
    ${nice_cmd[@]+"${nice_cmd[@]}"} bash -c "${JOB_CMDS[$i]}" > "$log" 2>&1
    rc=$?
    echo "$rc $(( $(date +%s) - s ))" > "$OUT/logs/${name//[:\/]/-}.status"
    exit "$rc"
  ) &
  PIDS[$i]=$!
  RUNNING+=("$i")
}
stop_all() {
  local i
  for i in "${RUNNING[@]:-}"; do
    [ -n "$i" ] || continue
    kill -TERM -- "-${PIDS[$i]}" 2>/dev/null || kill -TERM "${PIDS[$i]}" 2>/dev/null || true
  done
}
trap 'stop_all' INT TERM

while [ "$NEXT" -lt "$TOTAL" ] || [ "${#RUNNING[@]}" -gt 0 ]; do
  while [ -z "$FAILED" ] && [ "$NEXT" -lt "$TOTAL" ] && [ "${#RUNNING[@]}" -lt "$JOBS" ]; do
    start_job "${DISPATCH_ORDER[$NEXT]}"; NEXT=$((NEXT + 1))
  done
  still=()
  for i in "${RUNNING[@]:-}"; do
    [ -n "$i" ] || continue
    if kill -0 "${PIDS[$i]}" 2>/dev/null; then
      still+=("$i")
    else
      wait "${PIDS[$i]}"; rc=$?
      if [ "$rc" -ne 0 ] && [ -z "$FAILED" ]; then FAILED="$i"; fi
    fi
  done
  RUNNING=("${still[@]:-}"); [ -n "${RUNNING[0]:-}" ] || RUNNING=()
  if [ -n "$FAILED" ]; then
    stop_all
    for i in "${RUNNING[@]:-}"; do [ -n "$i" ] && wait "${PIDS[$i]}" 2>/dev/null; done
    RUNNING=()
    NEXT="$TOTAL"
    break
  fi
  [ "${#RUNNING[@]}" -eq 0 ] && [ "$NEXT" -ge "$TOTAL" ] && break
  sleep 0.05
done

# Record newly-passed jobs in local prismd L1 AC (even if another sibling failed, clean exit-0 jobs are recorded).
if [ "$NO_PRISM_CACHE" != 1 ] && [ "${CMUX_PRISMD_DISABLE:-0}" != 1 ] && [ -s "$PRISM_STATE" ] && [ -f "$PRISM_HELPER" ]; then
  _prism_passed=()
  for _pi in "${!JOB_NAMES[@]}"; do
    _pn="${JOB_NAMES[$_pi]}"
    case "$PRISM_HITS" in *" $_pn "*) continue ;; esac
    _ps="$OUT/logs/${_pn//[:\/]/-}.status"
    if [ -f "$_ps" ] && [ "$(cut -d' ' -f1 "$_ps")" = "0" ]; then
      _prism_passed+=("$_pn")
    fi
  done
  if [ "${#_prism_passed[@]}" -gt 0 ]; then
    python3 -I "$PRISM_HELPER" record --repo "$ROOT" --state "$PRISM_STATE" --passed "${_prism_passed[@]}" >/dev/null 2>&1 || true
  fi
fi

elapsed=$(( $(date +%s) - started ))
if [ -n "$FAILED" ]; then
  name="${JOB_NAMES[$FAILED]}"
  log="$OUT/logs/${name//[:\/]/-}.log"
  IFS='|' read -r file line msg < <(first_error "$log")
  printf '%s\t%s\t%s\t%s\n' "$name" "$file" "$line" "$msg" > "$OUT/failure.tsv"
  echo "web bundle matrix: RED in ${elapsed}s: $name" >&2
  if [ -n "$file" ]; then echo "  ${file}:${line}: $msg" >&2; else echo "  $msg" >&2; fi
  echo "  log: $log" >&2
  echo "::error file=${file:-webviews/package.json},line=${line:-1},title=web bundle matrix ($name)::$msg"
  tail -n 25 "$log" >&2
  exit 1
fi
for i in "${!JOB_NAMES[@]}"; do
  _sn="${JOB_NAMES[$i]}"
  s="$OUT/logs/${_sn//[:\/]/-}.status"
  case "$PRISM_HITS" in
    *" $_sn "*) printf '  %-26s 0s (prismd)\n' "$_sn" ;;
    *) printf '  %-26s %ss\n' "$_sn" "$( [ -f "$s" ] && cut -d' ' -f2 "$s" || echo - )" ;;
  esac
done
if [ "$PRISM_HIT_COUNT" -gt 0 ]; then
  echo "web bundle matrix: green in ${elapsed}s (${#JOB_NAMES[@]} jobs, $JOBS at a time; $PRISM_HIT_COUNT cached via prismd)"
else
  echo "web bundle matrix: green in ${elapsed}s (${#JOB_NAMES[@]} jobs, $JOBS at a time)"
fi
if [ "$MADE_OUT" = 1 ] && [ "${CMUX_WEB_MATRIX_KEEP_OUT:-0}" = 0 ]; then rm -rf -- "$OUT"; fi
