#!/usr/bin/env bash
# Runs every test of cloud-ts/ (or the files named) and says whose red it is, one line for each failed test:
#   red: cloud-ts: FILE: NAME    fails the run; scripts/ci/new_red_only.sh compares these lines with the base's
#   unsteady: FILE: NAME         red once, green when its file ran again by itself: said, and fails nothing
#   not required: FILE: NAME     on the list test/not-required.txt: said, and fails nothing
# --with-acpmux: only the files that drive a real cmux agent daemon, with the binary CMUX_ACPMUX_BIN names. Without one
# those files skip every test: a plain run says so, and this one is red when a test skips.
# Needs bun on PATH.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
# The tests start `bun` themselves: a preload meant for another suite would reach every one of those processes.
unset BUN_OPTIONS
# Nor may a CI job's own GitHub login and address: a machine of a test is a process here and would have them. (With
# GITHUB_ACTIONS set, Bun also writes "::group::" before each file's name.)
unset GH_TOKEN $(compgen -e GITHUB_)
lock="${CI_TOOLS:-${TMPDIR:-/tmp}}/bun-install.lock"
if command -v flock >/dev/null; then flock "$lock" bun install --frozen-lockfile; else bun install --frozen-lockfile; fi ||
  { echo "red: cloud-ts: bun install"; exit 1; }
with_acpmux=0
if [[ "${1:-}" == --with-acpmux ]]; then
  with_acpmux=1
  [[ -f "${CMUX_ACPMUX_BIN:-}" && -x "$CMUX_ACPMUX_BIN" ]] || { echo "red: cloud-ts: CMUX_ACPMUX_BIN names no acpmux binary"; exit 1; }
  # shellcheck disable=SC2046 # one word per file
  set -- $(grep -lF 'test.skipIf(!BIN)(' test/*.test.ts)
  (( $# )) || { echo "red: cloud-ts: no test drives a real acpmux"; exit 1; }
elif [[ -z "${CMUX_ACPMUX_BIN:-}" ]]; then
  echo 'skipped: needs `acpmux`, runs in `agent-pane-real-acpmux`:' $(grep -lF 'test.skipIf(!BIN)(' test/*.test.ts)
fi
tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cloud-ts-tests.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
# No test acts as root. A machine of a test is a process on this computer, and where sudo asks for no password it mounted
# folders here for real, wrote /etc/gitconfig, and left root's files behind that the test could not remove.
mkdir "$tmp/bin"
printf '#!/bin/sh\necho "sudo: not in the tests of cloud-ts" >&2\nexit 1\n' > "$tmp/bin/sudo"
chmod +x "$tmp/bin/sudo"
export PATH="$tmp/bin:$PATH"

# reds OUTPUT: the failed tests of a run, as "red: ..." and "not required: ..." lines.
reds() {
  sed -E $'s/\x1b\\[[0-9;]*m//g' "$1" | awk '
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
      if (!(line in said)) print line
      said[line] = 1
    }
  ' test/not-required.txt -
}

# A process per file, 12 at once on the 8 cores of the landing check (they mostly wait): in one process for all of
# them, a file's environment and timers reach the files after it. Two minutes a test, not Bun's 5 s: that only ends one that hangs.
everything() {
  bun test --parallel="${CLOUD_TS_TEST_WORKERS:-12}" --timeout=120000 "$@" 2>&1 | tee "$tmp/all"
  return "${PIPESTATUS[0]}"
}
# counted: the run says how many tests of how many files it ran, and that is every file there is (or that was named).
# Bun has ended a run with code 0 and without that line (1 of 11 runs): nobody can say what it had run.
counted() {
  local ran
  ran="$(sed -nE $'s/\x1b\\[[0-9;]*m//g; s/^Ran [0-9]+ tests? across ([0-9]+) files?\\..*/\\1/p' "$tmp/all" | tail -n 1)"
  [[ -n "$ran" ]] && (( ran >= $1 ))
}
files=$#
(( files )) || files=$(( $(find . -name node_modules -prune -o -type f -name '*.test.ts*' -print | wc -l) ))
everything "$@"; rc=$?
if ! counted "$files"; then
  echo "== no count of $files files (exit $rc): once more"
  everything "$@"; rc=$?
  counted "$files" || { echo "red: cloud-ts: the run did not say that it ran all $files files"; exit 1; }
fi
if (( with_acpmux )) && sed $'s/\x1b\\[[0-9;]*m//g' "$tmp/all" | grep -E '^ *[1-9][0-9]* skip$|^\(skip\) '; then
  echo "red: cloud-ts: a test that needs acpmux skipped itself where there is one"; exit 1
fi
(( rc == 0 )) && exit 0
echo
reds "$tmp/all" > "$tmp/first"
[[ -s "$tmp/first" ]] || { echo "red: cloud-ts: the run failed and named no test"; exit 1; }
grep '^not required: ' "$tmp/first"
grep '^red: ' "$tmp/first" > "$tmp/red" || exit 0
# A test that is red here and there among 870 would stop everybody's change: its file runs once more, by itself. What a
# change broke is red again. Many files at once are no accident.
sed -E 's/^red: cloud-ts: ([^:]+): .*/\1/' "$tmp/red" | sort -u > "$tmp/files"
if (( $(wc -l < "$tmp/files") <= 4 )); then
  while IFS= read -r file; do
    echo "== again: $file"
    bun test --timeout=120000 "./$file" < /dev/null > "$tmp/again" 2>&1
    again=$?
    tail -n 60 "$tmp/again"
    grep -F "red: cloud-ts: $file: " "$tmp/red" > "$tmp/its"
    if (( again == 0 )); then
      sed 's/^red: cloud-ts: /unsteady: /' "$tmp/its"
    else
      reds "$tmp/again" | grep '^red: ' > "$tmp/second"
      # It failed again and names no test: the first run's word stands.
      [[ -s "$tmp/second" ]] || cp "$tmp/its" "$tmp/second"
      grep -vxF -f "$tmp/second" "$tmp/its" | sed 's/^red: cloud-ts: /unsteady: /'
      cat "$tmp/second"
    fi
  done < "$tmp/files" | tee "$tmp/verdict"
  grep -q '^red: ' "$tmp/verdict" && exit 1
  exit 0
fi
cat "$tmp/red"
exit 1
