#!/usr/bin/env bash
# Runs every test of cloud-ts/ (or the files named) and says whose red it is, one line for each failed test:
#   red: cloud-ts: FILE: NAME    fails the run; scripts/ci/new_red_only.sh compares these lines with the base's
#   not required: FILE: NAME     on the list test/not-required.txt: said, and fails nothing
# Needs bun on PATH.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
# The tests start `bun` themselves: a preload meant for another suite would reach every one of those processes.
unset BUN_OPTIONS
lock="${CI_TOOLS:-${TMPDIR:-/tmp}}/bun-install.lock"
if command -v flock >/dev/null; then flock "$lock" bun install --frozen-lockfile; else bun install --frozen-lockfile; fi ||
  { echo "red: cloud-ts: bun install"; exit 1; }
out="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cloud-ts-tests.XXXXXX")"
trap 'rm -f "$out"' EXIT
# A process per file, 12 at once on the 8 cores of the landing check (they mostly wait): in one process for all of
# them, a file's environment and timers reach the files after it. Two minutes a test, not Bun's 5 s: that only ends one that hangs.
bun test --parallel="${CLOUD_TS_TEST_WORKERS:-12}" --timeout=120000 "$@" 2>&1 | tee "$out"
rc=${PIPESTATUS[0]}
(( rc == 0 )) && exit 0
echo
sed -E $'s/\x1b\\[[0-9;]*m//g' "$out" | awk '
  FNR == NR { sub(/[ \t]*#.*/, ""); if ($0 != "") spared[$0] = 1; next }
  /^[^ ]+\.test\.tsx?:$/ { file = substr($0, 1, length($0) - 1); next }
  /^[0-9]+ tests? failed:$/ { exit } # the list at the end names them again, without their files
  /^\(fail\) / { name = substr($0, 8); sub(/ \[[0-9.]+m?s\]$/, "", name); say(name) }
  /^# Unhandled error between tests/ { say("an error outside a test") }
  function held(name, on) { # the test, its file or a folder above it is on the list
    for (on in spared) if (file == on || file ": " name == on || (on ~ /\/$/ && index(file, on) == 1)) return 1
    return 0
  }
  function say(name, line) {
    line = (held(name) ? "not required: " : "red: cloud-ts: ") file ": " name
    if (line in said) return
    said[line] = 1; n++; print line
    if (!held(name)) reds++
  }
  END {
    if (!n) { print "red: cloud-ts: the run failed and named no test"; reds++ }
    exit reds ? 1 : 0
  }
' test/not-required.txt -
