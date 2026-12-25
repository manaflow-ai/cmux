#!/usr/bin/env bash
# measure_fetch_commit and measure_merge_base (scripts/measure/fetch-commit.sh) in a fleet step's kind of source: a
# shallow tree of one commit with no origin remote. The look of cmux#64687 died there with only "UPL cannot fetch
# <sha>" (step 0a796e7a, 2026-11-29). Here the public repository is a local one (CMUX_MEASURE_FETCH_URL).
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../fetch-commit.sh
source "$here/../fetch-commit.sh"
t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
fail=0; check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
g() { git -c gc.auto=0 -c maintenance.auto=false -c pack.threads=1 -c user.name=t -c user.email=t@t -c init.defaultBranch=main "$@"; }

g init -q "$t/pub"
{
  ts=1700000000
  for i in $(seq 1 30); do
    ts=$((ts + 1))
    printf 'commit refs/heads/main\nmark :%d\ncommitter t <t@t> %d +0000\ndata %d\nc%d\nM 100644 inline f\ndata %d\n%d\n' \
      "$i" "$ts" "$(( ${#i} + 1 ))" "$i" "$(( ${#i} + 1 ))" "$i"
  done
  for i in 1 2 3; do
    ts=$((ts + 1))
    printf 'commit refs/heads/nightly\ncommitter t <t@t> %d +0000\ndata 2\nn%d\n' "$ts" "$i"
    if (( i == 1 )); then printf 'from :10\n'; fi
    printf 'M 100644 inline n\ndata 3\nn%d\n' "$i"
  done
  printf 'done\n'
} | g -C "$t/pub" fast-import --quiet
g -C "$t/pub" checkout -q main
fork="$(git -C "$t/pub" rev-parse HEAD~20)"
nightly="$(git -C "$t/pub" rev-parse nightly)"
head="$(git -C "$t/pub" rev-parse main)"
git -C "$t/pub" config uploadpack.allowAnySHA1InWant true
git -C "$t/pub" config pack.threads 1

# The step source: one commit deep, origin removed, and auto-gc as eager as it gets.
g clone -q --depth=1 "file://$t/pub" "$t/step" 2>/dev/null
git -C "$t/step" remote remove origin
git -C "$t/step" config gc.auto 1
export CMUX_MEASURE_FETCH_URL="file://$t/pub"
# No fleet mirror unless a case names one: the host running this test may have a real one.
export CMUX_CI_STEP_GLAEDA_MIRROR_DIR="$t/no-mirror"

check "fetches a commit with no origin" 'measure_fetch_commit "$t/step" "$nightly" 2>"$t/err" && git -C "$t/step" cat-file -e "$nightly^{commit}"'
check "stays shallow (depth 1, not the whole history)" '[[ "$(git -C "$t/step" rev-parse --is-shallow-repository)" == true ]] && ! git -C "$t/step" cat-file -e "$nightly~1^{commit}" 2>/dev/null'
base="$(measure_merge_base "$t/step" "$nightly" "$head" 2>"$t/err")"
check "deepens to the merge base" '[[ "$base" == "$fork" ]]'

bad="$(printf 'f%.0s' $(seq 1 40))"
measure_fetch_commit "$t/step" "$bad" 2>"$t/err"; rc=$?
check "a missing commit fails" '(( rc == 1 ))'
check "the failure names no origin" 'grep -q "origin: no origin remote" "$t/err"'
check "the failure carries git's own error" 'grep -q "file://$t/pub (try 1): .*\S" "$t/err"'

# A broken partial clone (cmux18, steps debd78f3 and e55f7d29): every plain fetch dies in index-pack, and only a
# --refetch, which leans on no local object, gets through. A git shim plays that checkout.
realgit="$(command -v git)"; mkdir -p "$t/shim"
cat >"$t/shim/git" <<SHIM
#!/usr/bin/env bash
if [[ " \$* " == *" fetch "* && " \$* " != *" --refetch "* ]]; then
  echo "fatal: invalid index-pack output" >&2; exit 128
fi
exec "$realgit" "\$@"
SHIM
chmod +x "$t/shim/git"
g clone -q --depth=1 "file://$t/pub" "$t/broken" 2>/dev/null
git -C "$t/broken" remote remove origin
PATH="$t/shim:$PATH" measure_fetch_commit "$t/broken" "$nightly" 2>"$t/err"; rc=$?
check "a broken partial clone fetches by --refetch" '(( rc == 0 )) && git -C "$t/broken" cat-file -e "$nightly^{commit}"'
base="$(PATH="$t/shim:$PATH" measure_merge_base "$t/broken" "$nightly" "$head" 2>"$t/err")"
check "and deepens to the merge base by --refetch" '[[ "$base" == "$fork" ]]'
PATH="$t/shim:$PATH" measure_fetch_commit "$t/broken" "$bad" 2>"$t/err"
check "a refetch that fails is named in the refusal" 'grep -q "(refetch): .*\S" "$t/err"'
# GitHub stalls (steps 89f83cfe, 61c58ce4, 2026-12-01: "curl 28 Operation too slow" deepening history): the public
# repository fails and the controller's git proxy (CMUX_CI_GIT_PROXY, named by the fleet worker) serves the fetch.
mkdir -p "$t/proxy/manaflow-ai"; g clone -q --bare "file://$t/pub" "$t/proxy/manaflow-ai/cmux.git"
git -C "$t/proxy/manaflow-ai/cmux.git" config uploadpack.allowAnySHA1InWant true
git -C "$t/proxy/manaflow-ai/cmux.git" config pack.threads 1
g clone -q --depth=1 "file://$t/pub" "$t/stalled" 2>/dev/null
git -C "$t/stalled" remote remove origin
base="$(CMUX_MEASURE_FETCH_URL="file://$t/gone" CMUX_CI_GIT_PROXY="file://$t/proxy/" measure_merge_base "$t/stalled" "$nightly" "$head" 2>"$t/err")"
check "a dead public repository falls back to the controller's git proxy" '[[ "$base" == "$fork" ]]'
CMUX_MEASURE_FETCH_URL="file://$t/gone" measure_fetch_commit "$t/stalled" "$bad" 2>"$t/err"
check "with no proxy named, the refusal names the remote it tried" 'grep -q "file://$t/gone (try 1)" "$t/err"'
# A warm slot on a fleet Mac (cargo-test-macos.sh, 2026-12-10: "'origin' does not appear to be a
# git repository"): no origin, and GitHub unreachable, but the fleet's local mirror has the commit.
mkdir -p "$t/fleet"; g clone -q --bare "file://$t/pub" "$t/fleet/cmux.git"
git -C "$t/fleet/cmux.git" config uploadpack.allowAnySHA1InWant true
git -C "$t/fleet/cmux.git" config pack.threads 1
g clone -q --depth=1 "file://$t/pub" "$t/warm" 2>/dev/null
git -C "$t/warm" remote remove origin
CMUX_CI_STEP_GLAEDA_MIRROR_DIR="$t/fleet" CMUX_MEASURE_FETCH_URL="file://$t/gone" measure_fetch_commit "$t/warm" "$nightly" 2>"$t/err"; rc=$?
check "a warm slot with no origin fetches from the fleet mirror" '(( rc == 0 )) && git -C "$t/warm" cat-file -e "$nightly^{commit}"'
check "the mirror comes before the public repository" '[[ "$(CMUX_CI_STEP_GLAEDA_MIRROR_DIR="$t/fleet" measure_fetch_remotes "$t/warm" | head -1)" == "$t/fleet/cmux.git" ]]'
check "an absent mirror is not tried" '! measure_fetch_remotes "$t/warm" | grep -q no-mirror'
check "cargo-test-macos.sh fetches through measure_fetch_commit, not origin alone" 'grep -q "measure_fetch_commit \"\$root\" \"\$ref\"" "$here/../cargo-test-macos.sh" && ! grep -q "fetch .*origin \"\$ref\"" "$here/../cargo-test-macos.sh"'
check "the stall bound is the measure's own, not the worker's 300 s" 'grep -q "GIT_HTTP_LOW_SPEED_TIME=\"\${CMUX_MEASURE_FETCH_STALL_S:-60}\"" "$here/../fetch-commit.sh"'
exit "$fail"
