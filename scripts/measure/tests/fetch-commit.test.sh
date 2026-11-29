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
g() { git -c user.name=t -c user.email=t@t -c init.defaultBranch=main "$@"; }

g init -q "$t/pub"
for i in $(seq 1 30); do echo "$i" >"$t/pub/f"; g -C "$t/pub" add f; g -C "$t/pub" commit -qm "c$i"; done
fork="$(git -C "$t/pub" rev-parse HEAD~20)"
g -C "$t/pub" checkout -q -b nightly "$fork"
for i in 1 2 3; do echo "n$i" >"$t/pub/n"; g -C "$t/pub" add n; g -C "$t/pub" commit -qm "n$i"; done
nightly="$(git -C "$t/pub" rev-parse HEAD)" head="$(git -C "$t/pub" rev-parse main)"
g -C "$t/pub" checkout -q main
git -C "$t/pub" config uploadpack.allowAnySHA1InWant true

# The step source: one commit deep, origin removed, and auto-gc as eager as it gets.
git clone -q --depth=1 "file://$t/pub" "$t/step" 2>/dev/null
git -C "$t/step" remote remove origin
git -C "$t/step" config gc.auto 1
export CMUX_MEASURE_FETCH_URL="file://$t/pub"

check "fetches a commit with no origin" 'measure_fetch_commit "$t/step" "$nightly" 2>"$t/err" && git -C "$t/step" cat-file -e "$nightly^{commit}"'
check "stays shallow (depth 1, not the whole history)" '[[ "$(git -C "$t/step" rev-parse --is-shallow-repository)" == true ]] && ! git -C "$t/step" cat-file -e "$nightly~1^{commit}" 2>/dev/null'
base="$(measure_merge_base "$t/step" "$nightly" "$head" 2>"$t/err")"
check "deepens to the merge base" '[[ "$base" == "$fork" ]]'

bad="$(printf 'f%.0s' $(seq 1 40))"
measure_fetch_commit "$t/step" "$bad" 2>"$t/err"; rc=$?
check "a missing commit fails" '(( rc == 1 ))'
check "the failure names no origin" 'grep -q "origin: no origin remote" "$t/err"'
check "the failure carries git's own error" 'grep -q "file://$t/pub (try 1): .*\S" "$t/err"'
exit "$fail"
