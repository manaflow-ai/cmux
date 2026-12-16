#!/usr/bin/env bash
# scripts/ci/machine-channel-warm-target.sh pool-dir on an owned elastic runner (one runner name per job,
# one shared HOME): the tree a finished unit left is claimed whether or not the job asks for a private
# jobs/<job> target (MACHINE_CHANNEL_WARM_POOL_JOB, set on every thin machine-channel leg). Before, the
# private-job path skipped the claim, so the seed under the new runner name never existed and every
# leg re-seeded from R2 and built cold.
set -euo pipefail
SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/machine-channel-warm-target.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

triple=x86_64-unknown-linux-musl
home="$TMP/home"
root="$home/.cache/cmux-next-ci/cmux-tui-fat-warm/thin"
# systemd says every other unit is gone.
mkdir -p "$TMP/bin"
printf '#!/bin/sh\necho inactive\n' > "$TMP/bin/systemctl"; chmod +x "$TMP/bin/systemctl"

leave_tree() { # OWNER: a finished unit's recorded tree
  local seed="$root/$1/$triple/target"
  mkdir -p "$seed/$triple/release"
  echo built > "$seed/$triple/release/marker"
  echo src > "$seed/.machine-channel-warm-source"
  printf tc > "$seed/.machine-channel-warm-toolchain"
}
run() { # RUNNER JOB ARGS...
  local runner=$1 job=$2; shift 2
  env -u ACTIONS_RUNNER_HOOK_JOB_COMPLETED PATH="$TMP/bin:$PATH" HOME="$home" CMUX_RUNNER_HOME="$home" \
    RUNNER_NAME="$runner" RUNNER_TEMP="$TMP" MACHINE_CHANNEL_WARM_POOL_NAMESPACE=thin \
    MACHINE_CHANNEL_WARM_TOOLCHAIN=tc MACHINE_CHANNEL_WARM_POOL_JOB="$job" bash "$SCRIPT" "$@"
}

# A private job on a new elastic unit takes the tree the last unit left.
leave_tree host-el-aaaa
disk=$(run host-el-bbbb tree-1-1-x86 pool-dir "$triple" 2>"$TMP/claim.log")
[[ "$disk" == "$root/host-el-bbbb/$triple/jobs/tree-1-1-x86" ]] || fail "private job dir, got $disk"
[[ -f "$root/host-el-bbbb/$triple/target/$triple/release/marker" ]] \
  || fail "a private job claims the tree a finished unit left (log: $(cat "$TMP/claim.log"))"
[[ ! -e "$root/host-el-aaaa/$triple" ]] || fail "the claimed tree moves, it is not copied"
hit=$(run host-el-bbbb tree-1-1-x86 probe "$disk" "$triple")
[[ "$hit" == hit ]] || fail "the claimed seed probes as a hit, got $hit"

# The shared (no job) layout still claims as before.
leave_tree host-el-cccc
disk=$(run host-el-dddd "" pool-dir "$triple" 2>/dev/null)
[[ "$disk" == "$root/host-el-dddd/$triple" ]] || fail "shared dir, got $disk"
[[ -f "$disk/target/$triple/release/marker" ]] || fail "the shared layout claims the left tree"

echo "PASS: machine-channel-warm-target claim (2 cases)"
