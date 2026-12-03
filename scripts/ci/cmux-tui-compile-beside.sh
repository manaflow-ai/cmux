#!/usr/bin/env bash
# scripts/ci/cmux-tui-compile-beside.sh: cmux-tui-artifacts.yml's compile-check-fleet job, the fast compile verdict that
# runs beside the slow build legs, never before them.
#
#   cmux-tui-compile-beside.sh SHA BASE
#
# Runs the fleet's warm Linux compile of SHA (scripts/ci/head-compile.sh SHA BASE linux: its own warm target on the
# fleet, never a build leg's target directory) and writes `red=true|false` to $GITHUB_OUTPUT:
#   exit 0  it compiles: red=false. Nothing waited for this, so nothing was delayed.
#   exit 1  a compile error, or a stale Cargo.lock the legs build with --locked: red=true, with the first error line
#           as an annotation. The caller's stop-linux-legs-on-compile-red job then cancels the legs, which build the
#           same source and would fail on the same error.
#   other   no verdict (a busy fleet, a lost runner, no client): red=false with a notice. Never cancels a leg.
# It also writes `verdict=compiles|red|none` (exit 0, exit 1, other): stop-linux-legs-on-compile-red runs on a
# verdict and passes on `compiles`, so a base run that compiles supersedes an older red one. While it ran only on a red
# its every other run was `skipped`, and base-red readers kept a 2026-12-02 compile red for a day after it was fixed.
# Always exits 0: the verdict is the output. Leo, 2026-12-01: "why dont we run fast compile checks in PARALLEL to
# compiles?"
# A stale lock no leg reads is head-check's red (head_compile.py blames its merge) but not the legs': head-compile.sh is
# asked only about LEG_LOCKS (HEAD_COMPILE_LOCKS), so it passes, or gives no verdict when cargo check failed too.
# Env: HEAD_COMPILE (default scripts/ci/head-compile.sh beside this file), GITHUB_OUTPUT, RUNNER_TEMP.
set -uo pipefail
sha="${1:?usage: cmux-tui-compile-beside.sh SHA BASE}"
base="${2:?usage: cmux-tui-compile-beside.sh SHA BASE}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
check="${HEAD_COMPILE:-$here/head-compile.sh}"
log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-tui-compile-beside.$$.log"
# The Cargo.lock of every workspace a Linux leg of cmux-tui-build-package.yml's build job builds with --locked:
# cmux-tui and the agent screen detector. The cloud server, the browser host and the macOS plugin build only on the
# macOS legs, which stop-linux-legs-on-compile-red never cancels; cmux-rd's own build is optional (a warning).
# tests/test_head_compile.py keeps this the list of the build job's steps a Linux leg runs.
LEG_LOCKS="cmux-tui/Cargo.lock cmux-tui/bindings/examples/rust-agent-screen-detection/Cargo.lock"
started=$SECONDS
status=0
HEAD_COMPILE_QUEUE_TIMEOUT="${HEAD_COMPILE_QUEUE_TIMEOUT:-300}" HEAD_COMPILE_TIMEOUT="${HEAD_COMPILE_TIMEOUT:-900}" \
  HEAD_COMPILE_LOCKS="$LEG_LOCKS" bash "$check" "$sha" "$base" linux > "$log" 2>&1 || status=$?
tail -n 200 "$log"
took=$(( SECONDS - started ))
red=false
verdict=none
case "$status" in
  0)
    verdict=compiles
    echo "::notice title=cmux-tui compiles::${sha:0:12} compiles on the warm target (${took} s, beside the build legs)"
    ;;
  1)
    red=true
    verdict=red
    # The first coded rustc error, else the stale lock a leg reads, else the first error line: what the legs would have
    # reported much later. Not the first stale line: cargo-locks sorts them, and a lock no leg reads may come first.
    stale=""
    for lock in $LEG_LOCKS; do
      stale="$(grep -m 1 -F "stale: $lock: " "$log")" && break
    done
    first="$(grep -m 1 -E 'error\[E[0-9]{4}\]' "$log" || { [[ -n "$stale" ]] && echo "$stale"; } || grep -m 1 -E '^error' "$log" \
      || echo 'a compile error (see the log above)')"
    where="$(grep -m 1 -E '^ *--> ' "$log" | sed 's/^ *--> //' || true)"
    echo "::error title=cmux-tui does not compile::${sha:0:12}: ${first}${where:+ at $where} (found in ${took} s; the Linux build legs of this run are cancelled, they build the same source)"
    ;;
  *) echo "::notice title=no fast compile verdict::the warm compile check of ${sha:0:12} gave no verdict (exit ${status}, ${took} s); the build legs go on" ;;
esac
rm -f "$log"
[[ -z "${GITHUB_OUTPUT:-}" ]] || printf 'red=%s\nverdict=%s\n' "$red" "$verdict" >> "$GITHUB_OUTPUT"
exit 0
