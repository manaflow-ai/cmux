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

# An apostrophe in a ${var:-default} inside double quotes: bash 3.2 reads it as an open single quote, so the file ends
# inside a quote. cmux#75676 put `"... ${yielded_to:-the newer push's run}"` in
# scripts/ci/nightly-steps/resolve-leave-build-slot.sh, and bash 3.2 stopped parsing it ("line 232: syntax error:
# unexpected end of file").
printf '#!/usr/bin/env bash\nf() {\n  echo "yielded to ${to:-the newer push'"'"'s run}"\n}\nf\n' \
  >"$work/tree/scripts/ci/lib/default-quote.sh"
set +e
CMUX_PARSE_ROOT="$work/tree" CMUX_PARSE_BASH="$PARSE_BASH" \
  "$ROOT_DIR/scripts/ci/check-bash32-parse.sh" .github/workflows/w.yml >"$work/default-quote.out" 2>&1
status=$?
set -e
[ "$status" -ne 0 ] || { cat "$work/default-quote.out"; fail "check-bash32-parse.sh passed an apostrophe in a quoted \${var:-default}"; }
grep -q 'scripts/ci/lib/default-quote.sh' "$work/default-quote.out" \
  || { cat "$work/default-quote.out"; fail "the default-quote file is not named"; }
rm "$work/tree/scripts/ci/lib/default-quote.sh"
# The real script parses under bash 3.2 again.
"$PARSE_BASH" -n "$ROOT_DIR/scripts/ci/nightly-steps/resolve-leave-build-slot.sh" \
  || fail "scripts/ci/nightly-steps/resolve-leave-build-slot.sh does not parse under bash 3.2"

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

# 2b. --every (the bash 3.2 guard's job and the step table's bash32-scripts step) reads every shell script in the tree
#     and fails on a bash 4 feature, whatever the script's name or caller: cmux#68321's mapfile in
#     scripts/ci/ios_fast_verdict.sh parsed, passed the old name filter (*mac*), and failed on every fleet Mac (run
#     46529920060: "mapfile: command not found").
rm -rf "$work/tree"
mkdir -p "$work/tree/scripts/ci" "$work/tree/tools/deep/er" "$work/tree/web/services/vms/images/devbox"
printf '#!/usr/bin/env bash\necho ok\n' >"$work/tree/scripts/ci/good.sh"
git -C "$work/tree" init -q
check_index() { # expected-status out-file
  local want="$1" out="$2" status
  set +e
  CMUX_PARSE_ROOT="$work/tree" CMUX_PARSE_BASH="$PARSE_BASH" \
    "$ROOT_DIR/scripts/ci/check-bash32-parse.sh" --every >"$out" 2>&1
  status=$?
  set -e
  if [ "$want" = pass ] && [ "$status" -ne 0 ]; then cat "$out"; fail "--every refused $(basename "$out" .out)"; fi
  if [ "$want" = fail ] && [ "$status" -eq 0 ]; then cat "$out"; fail "--every passed $(basename "$out" .out)"; fi
  return 0
}
# Each rewrite below is a new tracked input. Keep staging separate from check_index() so the untracked
# and sparse-checkout cases can change the working tree without changing the index.
every() {
  git -C "$work/tree" add -A
  check_index "$@"
}
every pass "$work/clean.out"
feature="$work/tree/tools/deep/er/feature.sh"
# The ios-fast line itself, and each other bash 4 feature, one script at a time, in a script nothing names (a sibling
# run through $SCRIPT_DIR, or `source`d, is no different).
while IFS='|' read -r name line; do
  printf '#!/usr/bin/env bash\nset -uo pipefail\nf=/dev/null\n%s\n' "$line" >"$feature"
  every fail "$work/feature-$name.out"
  grep -q 'tools/deep/er/feature.sh,line=4::' "$work/feature-$name.out" \
    || { cat "$work/feature-$name.out"; fail "$name: the file and line are not named"; }
done <<'CASES'
mapfile|    mapfile -t failed_ids < "$failed_file"
readarray|readarray -t lines < "$f"
ifs-mapfile|IFS= mapfile -t x < "$f"
builtin-mapfile|builtin mapfile -t x < "$f"
command-readarray|command readarray -t x < "$f"
declare-A|declare -A seen=()
local-n|f() { local -n ref=$1; }
local-dash|f() { local -; set -x; }
lower|x="${x,,}"
upper|echo "${want^^}"
first-upper|echo "${want^}"
positional|mode="${1,,}"
all-args|all="${@^^}"
pipe-amp|make |& tee log
pipe-amp-tight|make 2>&1|&tee log
append-amp|make &>> log
wait-n|wait -n || true
neg-index|echo "${a[-1]}"
neg-assign|a[-1]=x
named-fd|exec {lock}>"$f.lock"
coproc|coproc cat
test-v|[[ -v name ]] && echo set
test-v-and|[[ -n "$f" && -v name ]] && echo set
read-N|read -N 1 c
printf-T|printf '%(%H)T\n' -1
transform|echo "${x@Q}"
bash-c|nohup bash -c 'mapfile -t skips < "$1/skips"; echo "${skips[@]}"' _ "$f" &
CASES
# A heredoc fed to bash is a script.
cat >"$feature" <<'SH'
#!/usr/bin/env bash
bash <<'X'
mapfile -t q < f
X
SH
every fail "$work/bash-heredoc.out"
grep -q 'feature.sh,line=3::' "$work/bash-heredoc.out" || { cat "$work/bash-heredoc.out"; fail "a heredoc fed to bash is not read"; }
# A heredoc's Python body is data, an escaped \$ in an unquoted heredoc is text, a comment is prose, quoted text is
# prose (an awk program over several lines too), `command -v` after [[ ]] is not test -v, and a line marked ok is left
# alone.
cat >"$feature" <<'SH'
#!/usr/bin/env bash
# mapfile -t lines < "$f" and declare -A in a comment
python3 - <<'PY'
print("mapfile |& declare -A %(x)T")
PY
echo "$(( 1 << 3 ))"
echo "use 2>&1 | instead of |& here, and avoid &>>"
msg='printf %(%H)T is bash 4.2'
step="$(awk '
  in_step && /^ - (name:|&)/ { x=1 }
' f)"
cat >shim <<EOF
s=\$EPOCHREALTIME
EOF
[[ -n "$x" ]] && command -v grep >/dev/null
wait -n || true  # bash32-parse: ok (behind a Linux memory budget)
SH
every pass "$work/data.out"
# An expansion in an unquoted heredoc's body is live.
cat >"$feature" <<'SH'
#!/usr/bin/env bash
cat <<EOF
${x,,}
EOF
SH
every fail "$work/heredoc.out"
# A script marked skip, a zsh script and the Linux VM images are not read.
printf '#!/usr/bin/env bash\n# bash32-parse: skip (Linux only)\ndeclare -A m=()\n' >"$feature"
every pass "$work/skip-every.out"
grep -q 'Skipped tools/deep/er/feature.sh' "$work/skip-every.out" || { cat "$work/skip-every.out"; fail "the skip is not named"; }
printf '#!/bin/zsh\nfor f in *.pid(N); do :; done\n' >"$feature"
every pass "$work/zsh.out"
printf '#!/usr/bin/env bash\ndeclare -A m=()\n' >"$work/tree/web/services/vms/images/devbox/start.sh"
every pass "$work/image.out"
rm "$feature" "$work/tree/web/services/vms/images/devbox/start.sh"
# In a checkout: an untracked script is not read, and a tracked one a sparse checkout leaves off disk fails the check
# (passing without reading it says nothing; cmux#71998's first run passed that way).
printf '#!/usr/bin/env bash\necho fine\n' >"$work/tree/tools/deep/er/kept.sh"
every pass "$work/git.out"
printf '#!/usr/bin/env bash\nmapfile -t x < /dev/null\n' >"$work/tree/tools/deep/er/untracked.sh"
check_index pass "$work/untracked.out"
rm "$work/tree/tools/deep/er/untracked.sh"
git -C "$work/tree" update-index --skip-worktree tools/deep/er/kept.sh
rm "$work/tree/tools/deep/er/kept.sh"
check_index fail "$work/sparse.out"
grep -q 'not on disk' "$work/sparse.out" && grep -q 'tools/deep/er/kept.sh' "$work/sparse.out" \
  || { cat "$work/sparse.out"; fail "a tracked script missing from disk is not named"; }
rm -rf "$work/tree/.git"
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
