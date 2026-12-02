#!/usr/bin/env bash
# Behavior test: a script that macOS /bin/bash 3.2 cannot parse fails, both in
# scripts/ci/check-bash32-parse.sh and when notarize-nightly-dmg.sh runs.
# Runs on a macOS runner (signing-keychain-macos.yml, bash32-syntax), where
# /bin/bash is 3.2. CMUX_PARSE_BASH can point at another bash 3.2.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PARSE_BASH="${CMUX_PARSE_BASH:-/bin/bash}"
case "$("$PARSE_BASH" -c 'echo "${BASH_VERSINFO[0]}"')" in
  3) ;;
  *) echo "SKIP: $PARSE_BASH is not bash 3 (this test needs the macOS /bin/bash)"; exit 0 ;;
esac

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# The construct that broke nightly-next runs 39014131817 and 39014922771: a
# heredoc inside $(...) whose body has an apostrophe.
broken_function() {
  cat <<'SH'
broken_clock() {
  verdict="$(python3 - <<'PY'
# Apple's dates
print("x")
PY
)"
}
SH
}

# 1. The control: bash 3.2 really exits 0 on this parse error once an EXIT
#    trap is set. If this ever changes, the guards are still right, but say so.
{
  echo 'set -euo pipefail'
  echo 'trap "rm -f /dev/null.never" EXIT'
  broken_function
} >"$work/trap-masks.sh"
set +e
"$PARSE_BASH" "$work/trap-masks.sh" >/dev/null 2>&1
masked=$?
set -e
echo "control: bash 3.2 exit status of a parse error under an EXIT trap: $masked"

# 2. check-bash32-parse.sh fails on a broken scripts/ci file and names it, and
#    passes on a tree without one.
mkdir -p "$work/tree/scripts/ci/lib" "$work/tree/.github/workflows"
printf '#!/usr/bin/env bash\necho ok\n' >"$work/tree/scripts/ci/good.sh"
printf '#!/usr/bin/env bash\necho ok\n' >"$work/tree/scripts/named.sh"
printf 'run: ./scripts/named.sh\n' >"$work/tree/.github/workflows/w.yml"
CMUX_PARSE_ROOT="$work/tree" CMUX_PARSE_BASH="$PARSE_BASH" \
  "$ROOT_DIR/scripts/ci/check-bash32-parse.sh" .github/workflows/w.yml >"$work/ok.out" 2>&1 \
  || { cat "$work/ok.out"; fail "check-bash32-parse.sh refused a tree that parses"; }
grep -q 'Parsed 2 script' "$work/ok.out" || { cat "$work/ok.out"; fail "the workflow-named script was not parsed"; }

{ echo '#!/usr/bin/env bash'; broken_function; } >"$work/tree/scripts/ci/lib/broken.sh"
set +e
CMUX_PARSE_ROOT="$work/tree" CMUX_PARSE_BASH="$PARSE_BASH" \
  "$ROOT_DIR/scripts/ci/check-bash32-parse.sh" .github/workflows/w.yml >"$work/bad.out" 2>&1
status=$?
set -e
[ "$status" -ne 0 ] || { cat "$work/bad.out"; fail "check-bash32-parse.sh passed a broken scripts/ci file"; }
grep -q 'scripts/ci/lib/broken.sh' "$work/bad.out" || { cat "$work/bad.out"; fail "the broken file is not named"; }

# A broken script that only the workflow names is caught too.
rm "$work/tree/scripts/ci/lib/broken.sh"
{ echo '#!/usr/bin/env bash'; broken_function; } >"$work/tree/scripts/named.sh"
set +e
CMUX_PARSE_ROOT="$work/tree" CMUX_PARSE_BASH="$PARSE_BASH" \
  "$ROOT_DIR/scripts/ci/check-bash32-parse.sh" .github/workflows/w.yml >"$work/named.out" 2>&1
status=$?
set -e
[ "$status" -ne 0 ] || { cat "$work/named.out"; fail "check-bash32-parse.sh passed a broken workflow-named script"; }

# A broken scripts/measure file is caught (fleet Mac steps run those under
# /bin/bash 3.2; firstexec-study.sh had an apostrophe in a comment inside
# $(...)), and one marked bash32-parse: skip is not parsed.
rm "$work/tree/scripts/named.sh"
printf '#!/usr/bin/env bash\necho ok\n' >"$work/tree/scripts/named.sh"
mkdir -p "$work/tree/scripts/measure"
printf '#!/usr/bin/env bash\nx="$( { echo a\n  # a comment'"'"'s apostrophe\n  echo b; } | sort)"\necho "$x"\n' \
  >"$work/tree/scripts/measure/study.sh"
set +e
CMUX_PARSE_ROOT="$work/tree" CMUX_PARSE_BASH="$PARSE_BASH" \
  "$ROOT_DIR/scripts/ci/check-bash32-parse.sh" .github/workflows/w.yml >"$work/measure.out" 2>&1
status=$?
set -e
[ "$status" -ne 0 ] || { cat "$work/measure.out"; fail "check-bash32-parse.sh passed a broken scripts/measure file"; }
grep -q 'scripts/measure/study.sh' "$work/measure.out" || { cat "$work/measure.out"; fail "the broken measure file is not named"; }
printf '#!/usr/bin/env bash\n# bash32-parse: skip (test)\ncoproc C { cat; }\n' >"$work/tree/scripts/measure/study.sh"
CMUX_PARSE_ROOT="$work/tree" CMUX_PARSE_BASH="$PARSE_BASH" \
  "$ROOT_DIR/scripts/ci/check-bash32-parse.sh" .github/workflows/w.yml >"$work/skip.out" 2>&1 \
  || { cat "$work/skip.out"; fail "a bash32-parse: skip script was parsed"; }
grep -q 'Skipped scripts/measure/study.sh' "$work/skip.out" || { cat "$work/skip.out"; fail "the skip is not named"; }

# 2b. --every (the bash 3.2 guard's job and the step table's bash32-scripts step) fails on a bash 4 feature in any
#     script a job runs, whatever its name: cmux#68321's mapfile in scripts/ci/ios_fast_verdict.sh parsed, passed the
#     old name filter (*mac*), and failed on every fleet Mac (run 46529920060: "mapfile: command not found").
rm -rf "$work/tree"
mkdir -p "$work/tree/scripts/ci" "$work/tree/scripts/tools" "$work/tree/.github/workflows" "$work/tree/ci"
printf '#!/usr/bin/env bash\necho ok\n' >"$work/tree/scripts/ci/good.sh"
every() { # expected-status out-file [FILE ...]
  local want="$1" out="$2" status
  shift 2
  set +e
  CMUX_PARSE_ROOT="$work/tree" CMUX_PARSE_BASH="$PARSE_BASH" \
    "$ROOT_DIR/scripts/ci/check-bash32-parse.sh" --every "$@" >"$out" 2>&1
  status=$?
  set -e
  if [ "$want" = pass ] && [ "$status" -ne 0 ]; then cat "$out"; fail "--every refused $(basename "$out" .out)"; fi
  if [ "$want" = fail ] && [ "$status" -eq 0 ]; then cat "$out"; fail "--every passed $(basename "$out" .out)"; fi
  return 0
}
every pass "$work/clean.out"
# The ios-fast line itself, and each other bash 4 feature, one script at a time.
while IFS='|' read -r name line; do
  printf '#!/usr/bin/env bash\nset -uo pipefail\nf=/dev/null\n%s\n' "$line" >"$work/tree/scripts/ci/feature.sh"
  every fail "$work/feature-$name.out"
  grep -q 'scripts/ci/feature.sh,line=4::' "$work/feature-$name.out" \
    || { cat "$work/feature-$name.out"; fail "$name: the file and line are not named"; }
done <<'CASES'
mapfile|    mapfile -t failed_ids < "$failed_file"
readarray|readarray -t lines < "$f"
declare-A|declare -A seen=()
local-n|f() { local -n ref=$1; }
lower|x="${x,,}"
upper|echo "${want^^}"
pipe-amp|make |& tee log
append-amp|make &>> log
wait-n|wait -n || true
neg-index|echo "${a[-1]}"
named-fd|exec {lock}>"$f.lock"
coproc|coproc cat
test-v|[[ -v name ]] && echo set
printf-T|printf '%(%H)T\n' -1
transform|echo "${x@Q}"
CASES
# A heredoc's Python body is data, an expansion in an unquoted heredoc is not, a comment is prose, and a line marked
# ok or a script marked skip is left alone.
cat >"$work/tree/scripts/ci/feature.sh" <<'SH'
#!/usr/bin/env bash
# mapfile -t lines < "$f" and declare -A in a comment
python3 - <<'PY'
print("mapfile |& declare -A %(x)T")
PY
echo "$(( 1 << 3 ))"
wait -n || true  # bash32-parse: ok (behind a Linux memory budget)
SH
every pass "$work/data.out"
printf '#!/usr/bin/env bash\ncat <<EOF\n${x,,}\nEOF\n' >"$work/tree/scripts/ci/feature.sh"  # bash32-parse: ok (test data)
every fail "$work/heredoc.out"
printf '#!/usr/bin/env bash\n# bash32-parse: skip (Linux only)\ndeclare -A m=()\n' >"$work/tree/scripts/ci/feature.sh"
every pass "$work/skip-every.out"
grep -q 'Skipped scripts/ci/feature.sh' "$work/skip-every.out" || { cat "$work/skip-every.out"; fail "the skip is not named"; }
rm "$work/tree/scripts/ci/feature.sh"
# Outside scripts/ci: a script a FILE (a workflow, a composite action, a step table file) names, and one that script
# runs in turn, are read too; one nothing names is not.
mkdir -p "$work/tree/ci/steps.d"
printf '#!/usr/bin/env bash\nbash scripts/tools/deep.sh\n' >"$work/tree/scripts/tools/named.sh"
printf '#!/usr/bin/env bash\nmapfile -t x < /dev/null\n' >"$work/tree/scripts/tools/deep.sh"
printf '#!/usr/bin/env bash\nmapfile -t x < /dev/null\n' >"$work/tree/scripts/tools/unnamed.sh"
printf 'jobs:\n  a:\n    steps:\n      - run: ./scripts/tools/named.sh\n' >"$work/tree/.github/workflows/w.yml"
every fail "$work/closure.out" .github/workflows/w.yml
grep -q 'scripts/tools/deep.sh,line=2::' "$work/closure.out" || { cat "$work/closure.out"; fail "a script a named script runs is not read"; }
if grep -q 'unnamed.sh' "$work/closure.out"; then cat "$work/closure.out"; fail "a script nothing names was read"; fi
printf '[step.s]\nrun = """\nbash "$root/scripts/tools/named.sh"\n"""\n' >"$work/tree/ci/steps.d/s.toml"
every fail "$work/table.out" ci/steps.d/s.toml
grep -q 'scripts/tools/deep.sh' "$work/table.out" || { cat "$work/table.out"; fail "the step table's script is not read"; }
rm "$work/tree/ci/steps.d/s.toml" "$work/tree/.github/workflows/w.yml"
# The default mode (the nightly's and stable's signing steps) keeps its old reach: a scripts/ci file not named for
# the Mac may still call mapfile there (the nightly checks an older build tree with this file's newer rules).
printf '#!/usr/bin/env bash\nmapfile -t x < /dev/null\n' >"$work/tree/scripts/ci/plain.sh"
CMUX_PARSE_ROOT="$work/tree" CMUX_PARSE_BASH="$PARSE_BASH" \
  "$ROOT_DIR/scripts/ci/check-bash32-parse.sh" >"$work/default.out" 2>&1 \
  || { cat "$work/default.out"; fail "the default mode refused a script --every alone refuses"; }
mv "$work/tree/scripts/ci/plain.sh" "$work/tree/scripts/ci/mac-plain.sh"
set +e
CMUX_PARSE_ROOT="$work/tree" CMUX_PARSE_BASH="$PARSE_BASH" \
  "$ROOT_DIR/scripts/ci/check-bash32-parse.sh" >"$work/default-mac.out" 2>&1
status=$?
set -e
[ "$status" -ne 0 ] || { cat "$work/default-mac.out"; fail "the default mode passed mapfile in a Mac-named script"; }

# 3. notarize-nightly-dmg.sh with the same broken code appended exits 2 under
#    /bin/bash 3.2, before it touches anything, instead of the old exit 0.
cp "$ROOT_DIR/scripts/ci/notarize-nightly-dmg.sh" "$work/notarize-broken.sh"
broken_function >>"$work/notarize-broken.sh"
set +e
"$PARSE_BASH" "$work/notarize-broken.sh" "$work/none.app" "$work/r.dmg" "$work/i.dmg" >"$work/notarize.out" 2>&1
status=$?
set -e
[ "$status" -eq 2 ] || { cat "$work/notarize.out"; fail "a broken notarize-nightly-dmg.sh exited $status, not 2"; }
grep -q 'does not parse' "$work/notarize.out" || { cat "$work/notarize.out"; fail "no parse error message"; }

# 4. The real script parses under bash 3.2 and still fails on a missing app.
"$PARSE_BASH" -n "$ROOT_DIR/scripts/ci/notarize-nightly-dmg.sh" || fail "notarize-nightly-dmg.sh does not parse"
set +e
"$PARSE_BASH" "$ROOT_DIR/scripts/ci/notarize-nightly-dmg.sh" "$work/none.app" "$work/r.dmg" "$work/i.dmg" >"$work/missing.out" 2>&1
status=$?
set -e
[ "$status" -ne 0 ] || { cat "$work/missing.out"; fail "notarize-nightly-dmg.sh exited 0 for a missing app"; }

# 5. A failure after the EXIT trap is set keeps its status: every tool the
#    script calls is a stub that exits 7, so the first one ends the run with 7.
mkdir -p "$work/stub-bin" "$work/stub.app/Contents/Library"
printf '#!/bin/sh\nexit 7\n' >"$work/stub-bin/fail7"
chmod +x "$work/stub-bin/fail7"
stub="$work/stub-bin/fail7"
set +e
APPLE_SIGNING_IDENTITY=stub CMUX_SKIP_NOTARIZATION=true CMUX_STAPLE_APP_IN_DMG=false \
  CMUX_CREATE_DMG_TOOL="$stub" CMUX_CODESIGN_TOOL="$stub" CMUX_XCRUN_TOOL="$stub" \
  CMUX_HDIUTIL_TOOL="$stub" CMUX_SPCTL_TOOL="$stub" CMUX_SMOKE_TOOL="$stub" \
  CMUX_VERIFY_METADATA_TOOL="$stub" CMUX_VERIFY_LICENSES_TOOL="$stub" \
  CMUX_SIGNING_KEYCHAIN_TOOL="$stub" \
  "$PARSE_BASH" "$ROOT_DIR/scripts/ci/notarize-nightly-dmg.sh" "$work/stub.app" "$work/r.dmg" "$work/i.dmg" >"$work/trap.out" 2>&1
status=$?
set -e
[ "$status" -eq 7 ] || { cat "$work/trap.out"; fail "a failing tool after the EXIT trap gave exit $status, not 7"; }

echo "PASS: bash 3.2 parse guards (check-bash32-parse.sh, notarize-nightly-dmg.sh)"
