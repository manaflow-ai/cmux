#!/usr/bin/env bash
# scripts/ci/cmux-tui-compile-beside.sh: cmux-tui-artifacts.yml's compile-check-fleet job, the fast compile verdict that
# runs beside the slow build legs, never before them.
#
#   cmux-tui-compile-beside.sh SHA BASE
#
# Runs the fleet's warm Linux compile of SHA (scripts/ci/head-compile.sh SHA BASE linux: its own warm target on the
# fleet, never a build leg's target directory) and writes `red=true|false` to $GITHUB_OUTPUT:
#   exit 0  it compiles: red=false. Nothing waited for this, so nothing was delayed.
#   exit 1  a compile error: red=true, with the first error lines as an annotation. The caller's
#           stop-linux-legs-on-compile-red job then cancels the legs, which build the same source.
#   other   no verdict (a busy fleet, a lost runner, no client): red=false with a notice. Never cancels a leg.
# Always exits 0: the verdict is the output. Leo, 2026-12-01: "why dont we run fast compile checks in PARALLEL to
# compiles?"
# Env: HEAD_COMPILE (default scripts/ci/head-compile.sh beside this file), GITHUB_OUTPUT, RUNNER_TEMP.
set -uo pipefail
sha="${1:?usage: cmux-tui-compile-beside.sh SHA BASE}"
base="${2:?usage: cmux-tui-compile-beside.sh SHA BASE}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
check="${HEAD_COMPILE:-$here/head-compile.sh}"
log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-tui-compile-beside.$$.log"
started=$SECONDS
status=0
HEAD_COMPILE_QUEUE_TIMEOUT="${HEAD_COMPILE_QUEUE_TIMEOUT:-300}" HEAD_COMPILE_TIMEOUT="${HEAD_COMPILE_TIMEOUT:-900}" \
  bash "$check" "$sha" "$base" linux > "$log" 2>&1 || status=$?
tail -n 200 "$log"
took=$(( SECONDS - started ))
red=false
case "$status" in
  0) echo "::notice title=cmux-tui compiles::${sha:0:12} compiles on the warm target (${took} s, beside the build legs)" ;;
  1)
    red=true
    # The first coded rustc error, else the first error line: what the legs would have reported much later.
    first="$(grep -m 1 -E 'error\[E[0-9]{4}\]' "$log" || grep -m 1 -E '^error' "$log" || echo 'a compile error (see the log above)')"
    where="$(grep -m 1 -E '^ *--> ' "$log" | sed 's/^ *--> //' || true)"
    echo "::error title=cmux-tui does not compile::${sha:0:12}: ${first}${where:+ at $where} (found in ${took} s; the Linux build legs of this run are cancelled, they build the same source)"
    ;;
  *) echo "::notice title=no fast compile verdict::the warm compile check of ${sha:0:12} gave no verdict (exit ${status}, ${took} s); the build legs go on" ;;
esac
rm -f "$log"
[[ -z "${GITHUB_OUTPUT:-}" ]] || echo "red=$red" >> "$GITHUB_OUTPUT"
exit 0
