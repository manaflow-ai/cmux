#!/usr/bin/env bash
# The cmux_next_ daemon tests: the gate the feat-cmux-next acpmux channel waits on (a pass writes
# tree/<key>/daemon-tests.json, and point-feat-channel moves only to a tree that has it).
#
# One command, so whatever runs the gate runs the same thing: the GitHub job
# (cmux-tui-artifacts.yml "cargo test cmux_next_") and our own machines, through the channel keeper
# (scripts/ci/cmux_tui_channel_keeper.py) or `cmux-ci test --ref SHA -- scripts/ci/cmux-next-daemon-tests.sh`.
# Leo, 2026-11-23, after the job's 60-minute limit held the channel: "but why is it a job. we own/should own
# the in-between. like ci v2. we own the end to end."
#
# Run from the repository root or cmux-tui/. The caller gives the tests a home of their own
# (ACPMUX_HOME, an empty ACPMUX_SOCKET, a short TMPDIR) and has zig, the ghostty-next submodule and the
# pinned Rust ready, as the workflow's earlier steps do.
# Exit 0: at least one cmux_next_ test ran and all passed. Anything else is red.
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
cd "$root/cmux-tui"
# Match the cmux-tui-artifacts job environment so the extracted gate stays identical to CI.
export CARGO_INCREMENTAL=0 CMUX_GHOSTTY_SRC="" GHOSTTY_ZIG_SOURCE=ghostty-next
# Match feat-parity-check.sh and cmux-tui-rust-check.sh channel tests so acpmux-build-id /
# cmux-build-identity stay fresh across commits and share kache keys (non-shipping tests).
export ACPMUX_BUILD_OVERRIDE="${ACPMUX_BUILD_OVERRIDE:-clippy-seed}"
export CMUX_TUI_BUILD_COMMIT="${CMUX_TUI_BUILD_COMMIT:-clippy-seed}"
export CMUX_TUI_BUILD_TIME="${CMUX_TUI_BUILD_TIME:-0}"
unset CMUX_ZIG ZIG
# Use lld on Linux when available and no linker override is already configured.
if [[ "$(uname -s)" == Linux ]] && command -v ld.lld >/dev/null 2>&1 \
  && [[ -z "${CARGO_ENCODED_RUSTFLAGS:-}" && "${RUSTFLAGS:-}" != *-fuse-ld* && "${RUSTFLAGS:-}" != *linker=* ]]; then
  has_linker_override=0
  while IFS= read -r var; do
    [[ -n "$var" ]] || continue
    if [[ "$var" == *_LINKER && -n "${!var:-}" ]]; then has_linker_override=1; break; fi
    if [[ "$var" == *_RUSTFLAGS && ( "${!var:-}" == *-fuse-ld* || "${!var:-}" == *linker=* ) ]]; then has_linker_override=1; break; fi
  done < <(compgen -v CARGO_TARGET_ || true)
  if (( has_linker_override == 0 )); then
    export RUSTFLAGS="${RUSTFLAGS:+${RUSTFLAGS} }-C link-arg=-fuse-ld=lld"
  fi
fi
# A small VM disk (a 67 GB loop volume held 4.9 GB at start) fills with the test binaries' debug info: job 147935090938
# (artifacts run 48195657000) had 62 GiB free at the floor check and lost its compile to "No space left on device"
# 14 min in (rustc-LLVM IO failure, ld Bus error), so the daemon-tests marker for that tree never came. The tests
# build with no debug info on every runner: a test failure's panic message keeps its file:line (a panic's Location
# needs no DWARF), and the build is faster and the target smaller. Same job, same 30-core pool slot, a rebuild after
# an acpmux edit: 575 s with line tables, 533 s with none (cmux-ci jobs 2986a64e, 2026-12-13); full debug info, which
# a runner with 100 GiB free used to keep, is slower and bigger still, and a target over the R2 cache's 28 GiB cap
# is not saved (cmux-tui-test-target.sh), so the next run rebuilds cold. A caller's CARGO_PROFILE_DEV_DEBUG wins.
export CARGO_PROFILE_DEV_DEBUG="${CARGO_PROFILE_DEV_DEBUG:-0}"
export CARGO_PROFILE_FAST_TEST_DEBUG="${CARGO_PROFILE_FAST_TEST_DEBUG:-${CARGO_PROFILE_DEV_DEBUG}}"
echo "cmux_next tests: building the test binaries with profile=fast-test debug=${CARGO_PROFILE_FAST_TEST_DEBUG}"
# The acpmux lib test rustc alone peaked at 19.8 GiB (max RSS, `cargo test -p acpmux --no-run -j1`, run 46182122708),
# past this job's memory.max of 14 GiB, so it was SIGKILLed at every job count (runs 46173475162, 46179078616: jobs
# 3, 2, then 1). It is already opt-level 0. Without line tables and with 16 codegen units in place of 256 the same
# build peaked at 11.4 GiB (run 46185372934). Only this gate's build changes; Cargo.toml's dev profile is untouched,
# and a caller's own value wins.
# They go to cargo as `--config` arguments: cargo reads no environment variable for a [profile.*.package.NAME] entry,
# so the exports this script had (CARGO_PROFILE_DEV_PACKAGE_ACPMUX_*) never reached acpmux (rustc 1.95: the acpmux
# units kept line tables and 256 codegen units; cmuxterm-hq docs/handbook/release-build-is-one-thread.md). The test
# profile inherits the dev profile's package entries, so `cargo test` gets them.
acpmux_profile_config=(
  --config "profile.fast-test.package.acpmux.debug=${CARGO_PROFILE_DEV_PACKAGE_ACPMUX_DEBUG:-0}"
  --config "profile.fast-test.package.acpmux.codegen-units=${CARGO_PROFILE_DEV_PACKAGE_ACPMUX_CODEGEN_UNITS:-16}"
)
log_dir="${RUNNER_TEMP:-$(mktemp -d)}"
# Bound cargo's parallel rustc by memory, the rule scripts/ci/cargo-groups.sh uses: one job per
# CARGO_GROUPS_GIB_PER_GROUP (4) GiB of the lesser of the cgroup's memory.max and MemAvailable, at least 1, at most
# the cores. Unbounded, every core ran a test-profile rustc (the acpmux and cmux-tui-core lib tests) in a 14 GiB pool
# slot and the kernel SIGKILLed them (cmux-tui artifacts run 46151055767, job 140997699588). An explicit
# CARGO_BUILD_JOBS wins; no cap and plenty of memory keeps every core.
# The memory reads take the same test hooks as cargo-groups.sh (CARGO_GROUPS_PROC_CGROUP, CARGO_GROUPS_CGROUP_ROOT,
# CARGO_GROUPS_MEMINFO), so scripts/ci/tests can stand a fake cgroup and /proc/meminfo in.
cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
budget=""
cg_root="${CARGO_GROUPS_CGROUP_ROOT:-/sys/fs/cgroup}"
rel=$(awk -F: '$1 == "0" { print $3; exit }' "${CARGO_GROUPS_PROC_CGROUP:-/proc/self/cgroup}" 2>/dev/null || true)
p="$cg_root${rel%/}"
while [[ -n "$rel" ]]; do
  v=$(cat "$p/memory.max" 2>/dev/null || true)
  if [[ "$v" =~ ^[0-9]+$ ]] && { [[ -z "$budget" ]] || ((v / 1073741824 < budget)); }; then budget=$((v / 1073741824)); fi
  [[ "$p" == "$cg_root" ]] && break
  p="${p%/*}"; [[ "$p" == "$cg_root"* ]] || break
done
avail=$(awk '$1 == "MemAvailable:" { print int($2 / 1048576); exit }' "${CARGO_GROUPS_MEMINFO:-/proc/meminfo}" 2>/dev/null || true)
if [[ -n "$avail" ]] && { [[ -z "$budget" ]] || ((avail < budget)); }; then budget=$avail; fi
# GIANTS_ONE_AT_A_TIME (scripts/ci/cargo-groups.sh, cargo-giant-lock.sh): the acpmux lib, the acpmux lib test and
# cmux-tui-core each hold about CARGO_GROUPS_GIANT_GIB (16) GiB in one rustc, so where the budget holds fewer than
# two (a 31 GiB nightly VM) they compile one at a time and the other crates keep the jobs. Sized by memory alone,
# two at once take an uncapped VM down (cmux-tui-artifacts run 46173391786 attempt 2, job 141099663884).
giant_gib=${CARGO_GROUPS_GIANT_GIB:-16}
giant_lock=""
if [[ -n "$budget" && -z "${CARGO_GROUPS_NO_GIANT_LOCK:-}" ]] && ((budget < 2 * giant_gib)) && command -v flock >/dev/null; then
  giant_lock=1
fi
# Bound cargo's parallel rustc by memory, the rule scripts/ci/cargo-groups.sh uses: one job per
# CARGO_GROUPS_GIB_PER_GROUP (4) GiB of the lesser of the cgroup's memory.max and MemAvailable, at least 1, at most
# the cores. Unbounded, every core ran a test-profile rustc (the acpmux and cmux-tui-core lib tests) in a 14 GiB pool
# slot and the kernel SIGKILLed them (cmux-tui artifacts run 46151055767, job 140997699588). An explicit
# CARGO_BUILD_JOBS wins; no cap and plenty of memory keeps every core.
# GIANT_RESERVE, as cargo-groups.sh keeps it: with the giants one at a time, one job is the giant's and holds
# giant_gib by itself, and only the rest of the budget is sized at 4 GiB a job. Sized from the whole budget, a
# 28 GiB nightly JIT VM (8 cores) ran 7 jobs, the acpmux lib test rustc beside six others, and the kernel SIGKILLed
# it 40 min in (peak 25.0 GiB; cmux-tui-artifacts run 46240504017, job 141276173202, 2026-11-29); attempt 2 began at
# minute 57 and the step's 65-minute limit cut it, so no tree got its daemon-tests marker and the channel stayed.
if [[ -z "${CARGO_BUILD_JOBS:-}" && -n "$budget" ]]; then
  per=${CARGO_GROUPS_GIB_PER_GROUP:-4}
  if [[ -n "$giant_lock" ]] && ((budget >= giant_gib)); then
    jobs=$((1 + (budget - giant_gib) / per))
  else
    jobs=$((budget / per))
  fi
  ((jobs >= 1)) || jobs=1; ((jobs <= cores)) || jobs=$cores
  export CARGO_BUILD_JOBS=$jobs
  if [[ -n "$giant_lock" ]]; then
    echo "cmux_next tests: ${budget} GiB of memory holds CARGO_BUILD_JOBS=$jobs of $cores cores (one giant's ${giant_gib} GiB kept aside)"
  else
    echo "cmux_next tests: ${budget} GiB of memory holds CARGO_BUILD_JOBS=$jobs of $cores cores"
  fi
fi
if [[ -n "$giant_lock" ]]; then
  export CARGO_GROUPS_GIANTS="${CARGO_GROUPS_GIANTS:-acpmux cmux_tui_core}"
  export CARGO_GROUPS_GIANT_LOCK="$log_dir/cmux-next-tests-giant.lock"
  export CARGO_GROUPS_INNER_WRAPPER="${RUSTC_WRAPPER:-}"
  RUSTC_WRAPPER="$root/scripts/ci/cargo-giant-lock.sh"
  export RUSTC_WRAPPER
  echo "cmux_next tests: ${budget} GiB holds fewer than two giants at ${giant_gib} GiB: $CARGO_GROUPS_GIANTS compile one at a time"
fi
log="$log_dir/cmux-next-tests.txt"

# This gate's own output root is cmux-tui/target. A runner that kept earlier builds there ran out of disk ("No space
# left on device", cmux-tui artifacts jobs 148265160005 and 148252848943, 2026-12-09) and no tree got its daemon-tests
# marker, so the feat-cmux-next channel stood on 50f274197 for 25 h. Below CMUX_NEXT_TESTS_MIN_FREE_GIB (default 30)
# free on the target's filesystem, drop that directory before building; again after an attempt that ran out of disk.
free_gib_at_target() { df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print int($4 / 1048576) }'; }
clean_own_target() { if [[ -d target ]]; then echo "cmux_next tests: cleaning cmux-tui/target ($1)" >&2; cargo clean 2>/dev/null || rm -rf target; fi; }
free_now=$(free_gib_at_target . || true)
if [[ "$free_now" =~ ^[0-9]+$ ]] && ((free_now < ${CMUX_NEXT_TESTS_MIN_FREE_GIB:-30})); then clean_own_target "${free_now} GiB free"; fi

# Only the members whose sources name cmux_next_ (the filter matches the
# test path, so no other member can hold one): skips the test binaries of
# every other member. Falls back to --workspace.
read -r -a members < <(printf '%s\n' "$(../scripts/ci/cmux-next-daemon-test-packages.sh)")
echo "cmux_next_ test members: ${members[*]}"
# The acpmux profile arguments ride with the package list into the one cargo test call below.
members+=("${acpmux_profile_config[@]}")
# Only the acpmux lib test shards that hold a cmux_next_ test (crates/acpmux/build.rs `test_shards`):
# the lib test rustc compiled all ~305k lines of the crate's test modules with the lib and peaked
# past a 16 GiB machine; the cmux_next_ tests sit in one shard. Prints nothing when it cannot place a
# test, and then every shard compiles. A caller's ACPMUX_TEST_SHARD wins.
if [[ -z "${ACPMUX_TEST_SHARD:-}" ]]; then
  ACPMUX_TEST_SHARD="$(python3 ../scripts/ci/acpmux-test-shards.py cmux_next_ || true)"
fi
if [[ -n "$ACPMUX_TEST_SHARD" ]]; then export ACPMUX_TEST_SHARD; echo "acpmux lib test shards: $ACPMUX_TEST_SHARD"; else unset ACPMUX_TEST_SHARD; fi
# Fail-open cross-commit prismd L1 AC check BEFORE compiling or running cmux_next_ daemon tests.
daemon_prism_state="$(mktemp -t daemon-tests-prism-state.XXXXXX)"
if [[ -f "$root/scripts/ci/cargo_test_verdict.py" ]] \
    && python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-check \
      --repo "$root" --mode daemon-tests --state "$daemon_prism_state"; then
  echo "cmux_next_ daemon tests: reused verified pass from prismd L1 AC"
  rm -f "$daemon_prism_state"
  exit 0
fi
# Isolate against stray /tmp/.git on long-lived hosts and cap libtest's RUST_TEST_THREADS to [2, 8]
# unless the caller explicitly set it (prevents 32-64 concurrent daemons starving 8s startup/idle tests).
daemon_tmp_base="${CMUX_DAEMON_TESTS_TMP_BASE:-/tmp}"
daemon_tmp_fallback="${CMUX_DAEMON_TESTS_TMP_FALLBACK:-/var/tmp}"
if [[ -e "$daemon_tmp_base/.git" ]]; then
  echo "::warning::cmux_next_ daemon tests: stray $daemon_tmp_base/.git found on host; switching TMPDIR to clean parent when available" >&2
  if [[ -d "$daemon_tmp_fallback" && -w "$daemon_tmp_fallback" && ! -e "$daemon_tmp_fallback/.git" ]]; then
    if [[ -z "${TMPDIR:-}" || "$TMPDIR" == "$daemon_tmp_base" || "$TMPDIR" == "$daemon_tmp_base/"* ]]; then
      export TMPDIR="$daemon_tmp_fallback"
    fi
  fi
fi
daemon_git_ceiling="/tmp:/var/tmp"
if [[ "$daemon_tmp_base" != "/tmp" && "$daemon_tmp_base" != "/var/tmp" ]]; then
  daemon_git_ceiling="${daemon_tmp_base%/}:$daemon_git_ceiling"
fi
export GIT_CEILING_DIRECTORIES="${GIT_CEILING_DIRECTORIES:+${GIT_CEILING_DIRECTORIES}:}$daemon_git_ceiling"
# One job per 6 GiB of a memory-capped runner (scripts/ci/cargo-mem-jobs.sh; -j4 in 14 GiB was still SIGKILLed): a `cmux-linux` pool slot shows 8
# threads under memory.max 14 GiB, and the test compile at -j8 had the kernel SIGKILL the cmux-tui-core, acpmux
# and cmux-tui rustc on all three attempts (job 140997699588, run 46151055767, 2026-11-28), so no tree got its
# daemon-tests marker and the feat-cmux-next channel stayed at 02b3b98c from 03:41Z. A caller's CARGO_BUILD_JOBS wins.
CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$(bash ../scripts/ci/cargo-mem-jobs.sh || true)}"
if [[ -n "$CARGO_BUILD_JOBS" ]]; then export CARGO_BUILD_JOBS; echo "CARGO_BUILD_JOBS=$CARGO_BUILD_JOBS"; else unset CARGO_BUILD_JOBS; fi
if [[ -z "${RUST_TEST_THREADS:-}" ]]; then
  daemon_test_threads="${CMUX_DAEMON_TEST_THREADS:-${CARGO_BUILD_JOBS:-8}}"
  if ! [[ "$daemon_test_threads" =~ ^[0-9]+$ ]]; then
    daemon_test_threads=8
  elif (( daemon_test_threads < 2 )); then
    daemon_test_threads=2
  elif (( daemon_test_threads > 8 )); then
    daemon_test_threads=8
  fi
  export RUST_TEST_THREADS="$daemon_test_threads"
fi
# What held the memory when the kernel SIGKILLed a rustc: this cgroup's peak, its anon, file and shmem split, and
# its OOM kills. Run 46173475162 (2026-11-28) had the acpmux lib test rustc SIGKILLed at CARGO_BUILD_JOBS=1 under
# memory.max 14 GiB, where cargo-mem-jobs.sh measures a lone acpmux rustc past 4 GiB: one rustc, or something
# beside it (a tmpfs, a leftover process), holds the rest, and the log could not say which.
cgroup_memory_report() {
  local rel dir k
  rel=$(awk -F: '$1 == "0" { print $3; exit }' /proc/self/cgroup 2>/dev/null) || return 0
  dir="/sys/fs/cgroup${rel%/}"
  [[ -r "$dir/memory.current" ]] || return 0
  printf 'cmux_next_ daemon tests memory (%s):' "$dir" >&2
  for k in memory.max memory.peak memory.current; do
    [[ -r "$dir/$k" ]] && printf ' %s=%s' "${k#memory.}" "$(cat "$dir/$k")" >&2
  done
  [[ -r "$dir/memory.stat" ]] && awk '$1 ~ /^(anon|file|shmem|kernel)$/ { printf " %s=%s", $1, $2 }' "$dir/memory.stat" >&2
  [[ -r "$dir/memory.events" ]] && awk '$1 == "oom_kill" { printf " oom_kill=%s", $2 }' "$dir/memory.events" >&2
  echo >&2
  ps -eo rss=,comm= --sort=-rss 2>/dev/null | head -5 | awk '{ printf "  rss %d MiB %s\n", $1 / 1024, $2 }' >&2 || true
}

status=1
for attempt in 1 2 3; do
  rm -f "$log"
  # One cargo invocation: a separate `-- --list` pass rebuilt acpmux and
  # cmux-tui before the real run (2m39s, run 38014219284). The filter
  # must still match tests: a run that passed none is red.
  status=0
  cargo test --profile fast-test "${members[@]}" --locked cmux_next_ 2>&1 | tee "$log" || status=$?
  # A stale Cargo.lock: named with its fix (cargo-locks.py explain), never retried.
  if [[ "$status" -ne 0 ]] && python3 ../scripts/cmux-next/cargo-locks.py explain "$log"; then
    exit "$status"
  fi
  # A rustc error[E...] is the source, not the runner: every attempt fails it the same way, so it is never
  # retried. Job 141050286394 (run 46168107258, 2026-11-28) recompiled an E0063 twice at fewer jobs and hit
  # the step's 65-minute limit: the red came an hour late and no tree got its marker meanwhile.
  if [[ "$status" -ne 0 ]] && grep -qE '^error\[E[0-9]+\]' "$log"; then
    echo "::error::cmux_next_ daemon tests: the code does not compile (the rustc error above); not retried" >&2
    exit "$status"
  fi
  if [[ "$status" -eq 0 ]]; then
    if grep -qE 'test result: ok\. [1-9][0-9]* passed' "$log"; then
      break
    fi
    echo "::error::cargo test ran no cmux_next_ test (the filter matched nothing)" >&2
    exit 1
  fi
  # Only a Cargo fetch failure, a SIGKILLed rustc or a full disk is retried (cmux#52064's rule, which the move into
  # this script in cmux#51800 dropped): a completed test failure and any unknown failure are terminal, the first log
  # and status kept (a repeat of an assertion cost 4.65 min a run). cmux-next-member-tests.sh keeps the same words.
  if ! grep -qE 'signal: 9, SIGKILL|No space left on device' "$log" && {
    grep -q 'test result: FAILED' "$log" \
      || ! grep -qiE 'spurious network error|failed to download|unable to update registry|failed to (fetch|get|query)|could not resolve host|couldn.t resolve host|connection (reset|refused|timed out)|operation timed out|ssl (connect )?error|http2 error|early eof|download of .* failed|registry index .*(failed|error)' "$log"
  }; then
    echo "::error::cmux_next_ daemon tests failed with a result that is not a Cargo fetch failure; not retried (first log and status kept)" >&2
    exit "$status"
  fi
  if [[ "$status" -ne 0 ]] && grep -q 'No space left on device' "$log"; then
    clean_own_target "attempt $attempt ran out of disk"
  fi
  if [[ "$attempt" -lt 3 ]]; then
    # A rustc the kernel SIGKILLed (no error[...] line) fails the same way at the same -j: halve the jobs.
    if grep -q 'signal: 9, SIGKILL' "$log"; then
      cgroup_memory_report
      jobs="${CARGO_BUILD_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
      export CARGO_BUILD_JOBS=$(((jobs + 1) / 2))
      echo "cmux_next_ daemon tests: a rustc was SIGKILLed (out of memory); attempt $((attempt + 1)) runs CARGO_BUILD_JOBS=$CARGO_BUILD_JOBS" >&2
    fi
    echo "cmux_next_ daemon tests failed on attempt $attempt/3; retrying Cargo registry and build fetches" >&2
    sleep $((attempt * 10))
  fi
done
if [[ "$status" -ne 0 ]]; then
  rm -f "$daemon_prism_state"
  echo "::error::cmux_next_ daemon tests failed after 3 attempts" >&2
  exit "$status"
fi
if [[ -s "$daemon_prism_state" && -f "$root/scripts/ci/cargo_test_verdict.py" ]]; then
  python3 -I "$root/scripts/ci/cargo_test_verdict.py" prism-record --repo "$root" --state "$daemon_prism_state" >/dev/null 2>&1 || true
fi
rm -f "$daemon_prism_state"
