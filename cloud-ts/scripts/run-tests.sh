#!/usr/bin/env bash
# Runs every test of cloud-ts/ (or the files named) and says whose red it is, one line for each failed test:
#   red: cloud-ts: FILE: NAME    fails the run; scripts/ci/new_red_only.sh compares these lines with the base's
#   unsteady: FILE: NAME         red once, confirmed green on retry: said, and fails nothing
#   not required: FILE: NAME     on the list test/not-required.txt: said, and fails nothing
# Needs bun and python3 on PATH.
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
tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cloud-ts-tests.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
# No test acts as root. A machine of a test is a process on this computer, and where sudo asks for no password it mounted
# folders here for real, wrote /etc/gitconfig, and left root's files behind that the test could not remove.
mkdir "$tmp/bin"
printf '#!/bin/sh\necho "sudo: not in the tests of cloud-ts" >&2\nexit 1\n' > "$tmp/bin/sudo"
chmod +x "$tmp/bin/sudo"
export PATH="$tmp/bin:$PATH"

# A repeated file and test name cannot identify which sibling recovered.
: > "$tmp/ambiguous"
: > "$tmp/outside"
reds() {
  sed -E $'s/\x1b\\[[0-9;]*m//g' "$1" | awk -v ambiguous="$tmp/ambiguous" -v outside="$tmp/outside" '
    FILENAME != "-" { sub(/[ \t]*#.*/, ""); if ($0 != "") spared[$0] = 1; next }
    /^[^ ]+\.test\.tsx?:$/ { file = substr($0, 1, length($0) - 1); next }
    /^[0-9]+ tests? failed:$/ { exit } # the list at the end names them again, without their files
    /^\((fail|pass|skip|todo)\) / {
      name = substr($0, 8); sub(/ \[[0-9.]+m?s\]$/, "", name)
      key = "red: cloud-ts: " file ": " name
      if (seen[key]++) print key >> ambiguous
      if (/^\(fail\)/) say(name)
    }
    /^# Unhandled error between tests/ { say("an error outside a test", 1) }
    function held(name, on) { # the test, its file or a folder above it is on the list
      for (on in spared) if (file == on || file ": " name == on || (on ~ /\/$/ && index(file, on) == 1)) return 1
      return 0
    }
    function say(name, between, line) {
      line = (held(name) ? "not required: " : "red: cloud-ts: ") file ": " name
      if (between) print line >> outside
      if (!(line in said)) print line
      said[line] = 1
    }
  ' test/not-required.txt -
}

# Only Bun's JUnit test cases can prove a pass. A test can print "(pass)" on either stream.
# Walk nested suites in order: Bun's classname reverses nested describe names.
passes() {
  python3 -I - "$1" "$2" "$tmp/outside" <<'PYTHON'
import collections, sys, xml.etree.ElementTree as ET

def cases(suite, scope=()):
    for child in suite:
        name = scope + (child.attrib["name"],)
        if child.tag == "testsuite":
            yield from cases(child, name)
        elif child.tag == "testcase":
            yield child.attrib["file"], " > ".join(name), len(child) == 0

results = collections.defaultdict(list)
for suite in ET.parse(sys.argv[1]).getroot().findall("testsuite"):
    for file, name, passed in cases(suite):
        results[file, name].append(passed)
with open(sys.argv[3]) as f:
    outside = set(f.read().splitlines())
for (file, name), outcomes in results.items():
    if outcomes == [True] and "\n" not in name and "\r" not in name:
        print(f"red: cloud-ts: {file}: {name}")
    error = f"red: cloud-ts: {file}: an error outside a test"
    if sys.argv[2] == "0" and any(outcomes) and error in outside:
        print(error)
        outside.remove(error)
PYTHON
}

# Resolve earlier failures absent from the retry. Repeated failures belong to the retry itself.
reconcile() {
  local before=$1 after=$2 report=$3 status=$4
  : > "$tmp/passed"
  if [[ -s "$report" ]] && { (( status == 0 )) || [[ -s "$after" ]]; }; then
    passes "$report" "$status" | grep -vxF -f "$tmp/ambiguous" > "$tmp/passed" || : > "$tmp/passed"
  fi
  grep -vxF -f "$after" "$before" > "$tmp/original"
  grep -xF -f "$tmp/passed" "$tmp/original" | sed 's/^red: cloud-ts: /unsteady: /'
  grep -vxF -f "$tmp/passed" "$tmp/original"
}

# A process per file, 12 at once on the 8 cores of the landing check (they mostly wait): in one process for all of
# them, a file's environment and timers reach the files after it. Two minutes a test, not Bun's 5 s: that only ends one that hangs.
everything() {
  bun test --parallel="${CLOUD_TS_TEST_WORKERS:-12}" --timeout=120000 "$@" 2>&1 | tee "$tmp/all"
  return "${PIPESTATUS[0]}"
}
# counted FILES [OUTPUT [MIN_TESTS]]: Bun counted all expected files and enough tests.
# Bun has ended a run with code 0 and without that line (1 of 11 runs): nobody can say what it had run.
counted() {
  local tests ran
  read -r tests ran < <(
    sed -nE $'s/\x1b\\[[0-9;]*m//g; s/^Ran ([0-9]+) tests? across ([0-9]+) files?\\..*/\\1 \\2/p' "${2:-$tmp/all}" | tail -n 1
  )
  [[ -n "$ran" ]] && (( ran >= $1 && tests >= ${3:-0} ))
}
files=$#
(( files )) || files=$(( $(find . -name node_modules -prune -o -type f -name '*.test.ts*' -print | wc -l) ))
everything "$@"; rc=$?
if ! counted "$files"; then
  echo "== no count of $files files (exit $rc): once more"
  reds "$tmp/all" > "$tmp/partial"
  everything --reporter=junit --reporter-outfile "$tmp/suite.xml" "$@"; rc=$?
  if ! counted "$files"; then
    cat "$tmp/partial"
    echo "red: cloud-ts: the run did not say that it ran all $files files"
    exit 1
  fi
fi
(( rc == 0 )) && [[ ! -s "$tmp/partial" ]] && exit 0
echo
reds "$tmp/all" > "$tmp/first"
if [[ -s "$tmp/partial" ]]; then
  reconcile "$tmp/partial" "$tmp/first" "$tmp/suite.xml" "$rc" | tee "$tmp/carried"
  if grep -q '^red: ' "$tmp/carried"; then cat "$tmp/first"; exit 1; fi
fi
(( rc == 0 )) && [[ ! -s "$tmp/first" ]] && exit 0
[[ -s "$tmp/first" ]] || { echo "red: cloud-ts: the run failed and named no test"; exit 1; }
grep '^not required: ' "$tmp/first"
grep '^red: ' "$tmp/first" > "$tmp/red" || exit 0
# A test that is red here and there among 870 would stop everybody's change: its file runs once more, by itself. What a
# change broke is red again. Many files at once are no accident.
sed -E 's/^red: cloud-ts: ([^:]+): .*/\1/' "$tmp/red" | sort -u > "$tmp/files"
if (( $(wc -l < "$tmp/files") <= 4 )); then
  while IFS= read -r file; do
    echo "== again: $file"
    : > "$tmp/file.xml"
    bun test --timeout=120000 --reporter=junit --reporter-outfile "$tmp/file.xml" "./$file" < /dev/null > "$tmp/again" 2>&1
    again=$?
    tail -n 60 "$tmp/again"
    grep -F "red: cloud-ts: $file: " "$tmp/red" > "$tmp/its"
    reds "$tmp/again" | grep '^red: ' > "$tmp/second"
    counted 1 "$tmp/again" 1 || : > "$tmp/file.xml"
    reconcile "$tmp/its" "$tmp/second" "$tmp/file.xml" "$again"
    cat "$tmp/second"
  done < "$tmp/files" | tee "$tmp/verdict"
  grep -q '^red: ' "$tmp/verdict" && exit 1
  exit 0
fi
cat "$tmp/red"
exit 1
