#!/usr/bin/env bash
# The base autofix's cargo repairs, made where a cargo target is warm (cmux-next-base-autofix.yml cargo-repairs).
# The autofix job holds the push token, so it runs on a one-shot VM where every cargo build is cold: its acpmux
# protocol bless said "cargo test ran past its 900s budget (no warm build)" and was left. The read-only cargo-repairs
# job runs base-autofix.sh --cargo-only on a pool runner's kept target and hands cargo.txt, cargo.patch and
# cargo.flags to base-autofix-repair.sh (CARGO_REPAIRS_DIR), which applies the patch and drops the repairs that job
# ran; a patch that does not apply, or a round on a moved tip, runs them in the autofix job as before.
# No network, no cargo, no git push.
# Run by base-autofix-land.test.sh (base-autofix.sh reads the whole tree, so this is not a pool command of its own).
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos
ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
REPAIR="$ROOT_DIR/scripts/cmux-next/base-autofix-repair.sh"
workflow="$ROOT_DIR/.github/workflows/cmux-next-base-autofix.yml"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-base-autofix-cargo.XXXXXX")"
git_fixture_trap_exit 'rm -rf "$tmp"'
fail() { echo "FAIL: $*" >&2; cat "$tmp/out" >&2 2>/dev/null || true; exit 1; }

# --- base-autofix-repair.sh with the cargo-repairs job's result ---
cat > "$tmp/fake-autofix.sh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FAKE_ARGS"
FAKE
chmod +x "$tmp/fake-autofix.sh"
spec=cmux-tui/crates/acpmux/spec
repo="$tmp/repo"
mkdir -p "$repo/$spec" "$tmp/cr"
echo old > "$repo/$spec/acpmux-protocol.json"
git -C "$repo" init -q && git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm base
# The patch the cargo-repairs job's git diff makes for a blessed IR (written out, so this test reads only its inputs).
cat > "$tmp/cr/cargo.patch" <<PATCH
--- a/$spec/acpmux-protocol.json
+++ b/$spec/acpmux-protocol.json
@@ -1 +1 @@
-old
+new
PATCH
echo "fixed: blessed $spec/acpmux-protocol.json" > "$tmp/cr/cargo.txt"
printf '%s\n' --locks --api-compat --acpmux-ir --phone-api > "$tmp/cr/cargo.flags"
repair() { # [env...] -> the args base-autofix.sh got, on one line; the repair's output in $tmp/out
  : > "$tmp/args"
  env GRAPH=false SDK=true LOCKS=true ACPMUXIR=true PHONEAPI=true IOSFFI=true FMT=true \
    CMUX_BASE_AUTOFIX_SCRIPT="$tmp/fake-autofix.sh" FAKE_ARGS="$tmp/args" "$@" \
    bash "$REPAIR" "$repo" > "$tmp/out" 2>&1 || fail "the repair failed"
  tr '\n' ' ' < "$tmp/args"
}
args=" $(repair CARGO_REPAIRS_DIR="$tmp/cr")"
[[ "$(cat "$repo/$spec/acpmux-protocol.json")" == new ]] || fail "the cargo-repairs job's patch was not applied"
grep -qx "fixed: blessed $spec/acpmux-protocol.json" "$tmp/out" || fail "the cargo-repairs job's lines are not printed"
for unwanted in --acpmux-ir --phone-api; do
  [[ "$args" == *" $unwanted "* ]] && fail "a repair the cargo-repairs job ran still runs here: $unwanted in$args"
done
# What that job did not run (its own read of the areas had no iosffi) still runs here; --sdk still makes the bindings.
for want in --ios-ffi --sdk --locks --no-api-compat; do
  [[ "$args" == *" $want "* ]] || fail "the repair does not pass $want after the cargo-repairs patch:$args"
done
# The patch no longer applies (already applied): every cargo repair runs here.
args=" $(repair CARGO_REPAIRS_DIR="$tmp/cr")"
grep -q "cargo-repairs job's patch does not apply" "$tmp/out" || fail "a patch that does not apply is not reported"
for want in --acpmux-ir --phone-api --ios-ffi --sdk; do
  [[ "$args" == *" $want "* ]] || fail "a patch that does not apply drops $want:$args"
done
[[ "$args" == *" --no-api-compat "* ]] && fail "a patch that does not apply still skips the daemon ABI surface:$args"
git -C "$repo" checkout -q -- .
# A round on a moved tip ignores the older commit's result.
args=" $(repair CARGO_REPAIRS_DIR="$tmp/cr" CMUX_BASE_AUTOFIX_AGAIN=1)"
[[ "$(cat "$repo/$spec/acpmux-protocol.json")" == old ]] || fail "a round on a moved tip applied the older commit's cargo patch"
[[ "$args" == *" --acpmux-ir "* ]] || fail "a round on a moved tip drops --acpmux-ir:$args"
# No result (the job did not finish): nothing changes.
args=" $(repair CARGO_REPAIRS_DIR="$tmp/missing")"
[[ "$args" == *" --acpmux-ir "* && "$args" != *" --no-api-compat "* ]] || fail "a missing result changes the repairs:$args"
# An empty patch (nothing stale): the lines, and the repairs it ran do not run again.
: > "$tmp/cr/cargo.patch"
args=" $(repair CARGO_REPAIRS_DIR="$tmp/cr")"
[[ "$args" == *" --acpmux-ir "* ]] && fail "an empty cargo patch runs the bless here again:$args"

# base-autofix.sh --cargo-only and --no-api-compat: base-autofix.test.sh (base-autofix.sh reads the whole tree).
# --- The workflow wiring ---
job="$(awk '/^  cargo-repairs:/{f=1; print; next} f&&/^  [a-z]/{exit} f' "$workflow")"
[[ -n "$job" ]] || fail "the workflow has no cargo-repairs job"
grep -qE "^    runs-on: .*'cmux-linux' \}\}$" < <(printf '%s\n' "$job") || fail "the cargo-repairs job does not fall back to cmux-linux, where the pool keeps cargo targets"
# Its overflow label is Blacksmith (#77612): the kept target lives on a sticky disk there, which restore and record name.
disk=/home/runner/cmux-next-base-autofix-cargo-warm
grep -qF "useblacksmith/stickydisk@" < <(printf '%s\n' "$job") || fail "the cargo-repairs job mounts no sticky disk on Blacksmith, so it builds cold there"
grep -qF "path: $disk" < <(printf '%s\n' "$job") || fail "the sticky disk is not mounted at $disk"
grep -qF "pool-warm-target.sh restore base-autofix-cargo $disk" < <(printf '%s\n' "$job") || fail "the cargo-repairs job does not link the pool's or the disk's warm target"
grep -qF "pool-warm-target.sh record base-autofix-cargo $disk" < <(printf '%s\n' "$job") || fail "the cargo-repairs job does not record its warm target"
# A pool miss writes keep=true, not linked=true: record must run on it, or no pool job ever keeps a tree (job 150724571548).
record_if="$(printf '%s\n' "$job" | awk '/name: Record this runner.s warm cargo target/{getline; print; exit}')"
[[ "$record_if" == *"steps.warm.outputs.keep == 'true'"* ]] || fail "the record step skips a pool miss (keep=true): $record_if"
# The kept tree is about 40 GiB: a lower limit throws it away before every build. Recording bounds it below that limit.
max="$(sed -nE 's/^ *CMUX_POOL_WARM_TARGET_MAX_GIB: "([0-9]+)"$/\1/p' < <(printf '%s\n' "$job"))"
bound="$(sed -nE 's/.*target-prune\.sh "\$CARGO_TARGET_DIR" \$\(\(([0-9]+) \* 1024 \* 1024 \* 1024\)\).*/\1/p' < <(printf '%s\n' "$job"))"
((${max:-16} > ${bound:-0} && ${bound:-0} >= 60)) || fail "the cargo-repairs job drops its kept tree (limit ${max:-16} GiB, pruned to ${bound:-nothing} GiB)"
# The cargo steps share a deadline that ends them before the job's timeout, so record and the upload still run.
grep -qF "CMUX_BASE_AUTOFIX_CARGO_DEADLINE=" < <(printf '%s\n' "$job") || fail "the cargo-repairs job's steps have no shared deadline"
grep -qF "base-autofix.sh --cargo-only" < <(printf '%s\n' "$job") || fail "the cargo-repairs job does not run base-autofix.sh --cargo-only"
grep -qF "CMUX_BASE_AUTOFIX_CARGO_STEP_BUDGET_S" < <(printf '%s\n' "$job") || fail "the cargo-repairs job's cargo steps have no budget"
grep -qE "contents: write|secrets\." < <(printf '%s\n' "$job") && fail "the cargo-repairs job must stay read-only"
for flag in acpmuxir phoneapi iosffi sdk locks; do
  grep -qF "'$flag=true'" < <(printf '%s\n' "$job") || fail "the cargo-repairs job does not read the $flag area"
done
grep -qF 'CARGO_REPAIRS_DIR: ${{ runner.temp }}/cargo-repairs' "$workflow" || fail "the Repair step does not hand in the cargo-repairs result"
grep -qE "^    needs: \[[^]]*\bcargo-repairs\b" <(awk '/^  autofix:/{f=1} f&&/^    needs:/{print; exit}' "$workflow") \
  || fail "the autofix job does not wait for the cargo-repairs job"
echo "base-autofix cargo repairs: ok"
