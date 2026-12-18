#!/usr/bin/env bash
# Exercise the actual A/B entry point without a Mac, network, or app build.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../cmux-next/tests/lib/git-fixture.sh"
measure="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
git_fixture_trap_exit 'rm -rf -- "$tmp"'
mkdir -p "$tmp/repo/scripts/measure" "$tmp/repo/scripts/ci" "$tmp/repo/scripts/cmux-next" "$tmp/bin"
cp "$measure/quit-gamut.sh" "$tmp/repo/scripts/measure/"
cp "$measure/../ci/timeout.sh" "$tmp/repo/scripts/ci/"
cp "$measure/build-progress.sh" "$tmp/repo/scripts/measure/"
cp "$measure/fetch-commit.sh" "$tmp/repo/scripts/measure/"
touch "$tmp/repo/scripts/cmux-next/resolve-acpmux.sh" "$tmp/repo/scripts/cmux-next/bundle-screen-sharing-helper.sh"
# Source the actual carrier library, then stub only the expensive Mac build. Historical checkout must not
# prevent its progress helper from loading in the timeout subprocess (capture 1a2c975f23914675df34a454).
sed '/^main "\$@"; exit \$?$/d' "$measure/nightly-fresh-launch.sh" > "$tmp/repo/scripts/measure/nightly-fresh-launch.sh"
cat >> "$tmp/repo/scripts/measure/nightly-fresh-launch.sh" <<'LIB'
build_dmg() {
  declare -F measure_quiet >/dev/null || return 88
  measure_quiet "fixture" "$1/build-$2.log" echo "build detail $2"
  if [[ "$CASE" == build_timeout ]]; then sleep 30; fi
  [[ "$CASE" == second_side && "$2" == base ]] && return 0
  return 7
}
main "$@"; exit $?
LIB
cat > "$tmp/bin/git" <<'GIT'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TRACE"
case "$*" in
  *' rev-parse --show-toplevel') pwd ;;
  'rev-parse HEAD') echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ;;
  'rev-parse --is-shallow-repository') echo "$SHALLOW" ;;
  'cat-file '*) exit 1 ;;
  *' fetch '*)
    echo 'fetch progress'
    # The Mac's own mirror holds the commit and GitHub does not answer (fleet step 90a46598, 2026-12-16).
    [[ "$CASE" == mirror_first && "$*" == *github.com* ]] && exit 9
    [[ "$CASE" == fetch_timeout ]] && sleep 30
    [[ "$CASE" == fetch_failure ]] && exit 9
    exit 0 ;;
  *' checkout '*)
    # Historical commits need not contain the carrier's timeout or progress helpers.
    : > scripts/ci/timeout.sh
    rm -f scripts/measure/build-progress.sh
    exit 0 ;;
  *) exit 88 ;;
esac
GIT
printf '#!/usr/bin/env bash\necho fixture\n' > "$tmp/bin/sysctl"
cp "$tmp/bin/sysctl" "$tmp/bin/sw_vers"
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" TRACE="$tmp/trace"
# The fixture, not this machine, decides whether a fleet mirror exists; no controller proxy either.
export CMUX_CI_STEP_GLAEDA_MIRROR_DIR="$tmp/no-mirror"
unset CMUX_CI_GIT_PROXY CMUX_MEASURE_FETCH_URL
fail() { echo "FAIL quit-gamut-step-bounds: $*" >&2; exit 1; }
run_case() {
  export CASE="$1" SHALLOW="$2" CI_TIMEOUT_IMPL="$3"
  local expected="$4" budget="${5:-env}" rc started=$SECONDS budget_env=(GAMUT_BUILD_TIMEOUT_S=1) budget_arg=()
  # A fleet step's env is closed (the controller allowlists each name), so the build budget is an arg too.
  [[ "$budget" == arg ]] && budget_env=() budget_arg=(build_timeout=1)
  : > "$TRACE"
  cp "$measure/../ci/timeout.sh" "$tmp/repo/scripts/ci/timeout.sh"
  cp "$measure/build-progress.sh" "$tmp/repo/scripts/measure/build-progress.sh"
  set +e
  # An outer bound also detects leaked children that keep tee/command-substitution pipes open.
  output="$(cd "$tmp/repo" && env GAMUT_FETCH_TIMEOUT_S=1 ${budget_env[@]+"${budget_env[@]}"} \
    "$measure/../ci/timeout.sh" --kill-after=1 10 bash scripts/measure/quit-gamut.sh ${budget_arg[@]+"${budget_arg[@]}"} \
    base=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
    head=cccccccccccccccccccccccccccccccccccccccc 2>&1)"
  rc=$?
  set -e
  [[ "$rc" == "$expected" ]] || fail "$CASE/$CI_TIMEOUT_IMPL status $rc, want $expected: $output"
  (( SECONDS - started < 8 )) || fail "$CASE left a pipe/child open: $output"
  grep -q 'fetch progress' < <(printf '%s\n' "$output") || fail 'fetch progress missing'
  grep -q 'fetch progress' "$tmp/repo/.build/quit-gamut/fetch-bbbbbbbbbbbb.log" || fail 'fetch log missing'
  if [[ "$SHALLOW" == true ]]; then
    grep -q -- '--depth=1' "$TRACE" || fail 'shallow fetch lost depth'
  else
    if grep -q -- '--depth=1' "$TRACE"; then fail 'full fetch became shallow'; fi
  fi
  case "$CASE" in
    fetch_*)
      local fetch_rc=9
      [[ "$CASE" == fetch_timeout ]] && fetch_rc=124
      grep -q "finished rc=$fetch_rc" < <(printf '%s\n' "$output") || fail 'fetch status missing'
      if grep -q ' checkout ' "$TRACE"; then fail 'checkout after failed fetch'; fi ;;
    *)
      grep -q 'checkout --quiet --detach aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' "$TRACE" || fail 'carrier checkout not restored'
      grep -q 'build detail base' < <(printf '%s\n' "$output") || fail 'build tail missing'
      grep -q "finished rc=$expected" < <(printf '%s\n' "$output") || fail 'build status missing'
      if [[ "$CASE" == second_side ]]; then
        grep -q 'build detail head' < <(printf '%s\n' "$output") || fail 'head build did not run'
      fi ;;
  esac
  echo "ok $CASE shallow=$SHALLOW timeout=$CI_TIMEOUT_IMPL budget=$budget"
}
run_case build_failure false auto 7
run_case second_side true auto 7
run_case fetch_failure false auto 3
mkdir -p "$tmp/mirror/cmux.git"
CMUX_CI_STEP_GLAEDA_MIRROR_DIR="$tmp/mirror" run_case mirror_first false auto 7
grep -q -- "fetch .*$tmp/mirror/cmux.git" "$TRACE" || fail "mirror_first did not fetch from the Mac's mirror"
if grep -q 'fetch .*github.com' "$TRACE"; then fail 'mirror_first reached GitHub before the mirror'; fi
for implementation in auto perl; do
  run_case fetch_timeout true "$implementation" 3
  run_case build_timeout false "$implementation" 124
done
# Fleet job a02b23984bdaf046e4f8b9a8 (2026-12-15): a cold base build (acpmux from source, 28m55s) outgrew the fixed
# 2400s and the step exited 124 before any round; GAMUT_BUILD_TIMEOUT_S is not on the ci-step env allowlist.
run_case build_timeout false auto 124 arg
echo 'quit-gamut-step-bounds: ok'
