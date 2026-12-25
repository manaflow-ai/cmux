#!/usr/bin/env bash
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
cd "$root/cmux-tui"
export CARGO_INCREMENTAL=0 CMUX_GHOSTTY_SRC="" GHOSTTY_ZIG_SOURCE=ghostty-next
unset CMUX_ZIG ZIG
source "$root/scripts/ci/lib/cmux-next-gate-cargo.sh"
cmux_next_gate_cargo
echo "cmux_next tests: building the test binaries with profile=fast-test debug=${CARGO_PROFILE_FAST_TEST_DEBUG}"
log_dir="${RUNNER_TEMP:-$(mktemp -d)}"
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
giant_gib=${CARGO_GROUPS_GIANT_GIB:-16}
giant_lock=""
if [[ -n "$budget" && -z "${CARGO_GROUPS_NO_GIANT_LOCK:-}" ]] && ((budget < 2 * giant_gib)) && command -v flock >/dev/null; then
  giant_lock=1
fi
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

free_gib_at_target() { df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print int($4 / 1048576) }'; }
clean_own_target() { if [[ -d target ]]; then echo "cmux_next tests: cleaning cmux-tui/target ($1)" >&2; cargo clean 2>/dev/null || rm -rf target; fi; }
free_now=$(free_gib_at_target . || true)
if [[ "$free_now" =~ ^[0-9]+$ ]] && ((free_now < ${CMUX_NEXT_TESTS_MIN_FREE_GIB:-30})); then clean_own_target "${free_now} GiB free"; fi

read -r -a members < <(printf '%s\n' "$(../scripts/ci/cmux-next-daemon-test-packages.sh)")
echo "cmux_next_ test members: ${members[*]}"
members+=("${cmux_next_gate_args[@]}")
if [[ -z "${ACPMUX_TEST_SHARD:-}" ]]; then
  ACPMUX_TEST_SHARD="$(python3 ../scripts/ci/acpmux-test-shards.py cmux_next_ || true)"
fi
if [[ -n "$ACPMUX_TEST_SHARD" ]]; then export ACPMUX_TEST_SHARD; echo "acpmux lib test shards: $ACPMUX_TEST_SHARD"; else unset ACPMUX_TEST_SHARD; fi
CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$(bash ../scripts/ci/cargo-mem-jobs.sh || true)}"
if [[ -n "$CARGO_BUILD_JOBS" ]]; then export CARGO_BUILD_JOBS; echo "CARGO_BUILD_JOBS=$CARGO_BUILD_JOBS"; else unset CARGO_BUILD_JOBS; fi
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
  status=0
  cargo test "${members[@]}" --locked cmux_next_ 2>&1 | tee "$log" || status=$?
  if [[ "$status" -ne 0 ]] && python3 ../scripts/cmux-next/cargo-locks.py explain "$log"; then
    exit "$status"
  fi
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
  echo "::error::cmux_next_ daemon tests failed after 3 attempts" >&2
  exit "$status"
fi
