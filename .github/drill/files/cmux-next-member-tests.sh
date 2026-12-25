#!/usr/bin/env bash
set -euo pipefail
member="${1:?usage: $0 MEMBER_DIR [TEST FILTER]}"
only_test="${2:-}"
filter="${3:-cmux_next_}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo/cmux-tui"
read -r -a args < <(printf '%s\n' "$(../scripts/ci/cmux-next-daemon-test-packages.sh "$member")")
if [[ -n "$only_test" ]]; then
  [[ " ${args[*]} " == *" --test $only_test "* ]] || { echo "::error::$member's gate targets (${args[*]}) have no --test $only_test"; exit 2; }
  [[ "$filter" == *cmux_next_* ]] || { echo "::error::filter $filter selects tests the gate does not run (it holds no cmux_next_)"; exit 2; }
  read -r -a gate < <(printf '%s\n' "$(../scripts/ci/cmux-next-daemon-test-packages.sh)")
  args=()
  for ((i = 0; i < ${#gate[@]}; i++)); do
    if [[ "${gate[$i]}" == -p ]]; then args+=(-p "${gate[$((i + 1))]}"); fi
  done
  (( ${#args[@]} > 0 )) || args=(--workspace)  # the gate's own fallback when it cannot name its packages
  args+=(--test "$only_test")
fi
pkg="${args[1]}"
targets=("${args[@]:2}")
declare -A owners=(["$pkg"]="$repo/cmux-tui/$member")
for ((i = 0; i < ${#targets[@]}; i++)); do
  [[ "${targets[i]}" == -p ]] || continue
  for m in "$repo"/cmux-tui/crates/*/Cargo.toml; do
    [[ "$(sed -n 's/^name *= *"\([^"]*\)".*/\1/p' "$m" | head -n 1)" == "${targets[i + 1]}" ]] && owners["${targets[i + 1]}"]="${m%/Cargo.toml}"
  done
done
owner_args=()
for name in "${!owners[@]}"; do owner_args+=("$name=${owners[$name]}/Cargo.toml"); done
read -r -a gate < <(printf '%s\n' "$(../scripts/ci/cmux-next-daemon-test-packages.sh)")
selected=()
for ((i = 0; i < ${#gate[@]}; i++)); do
  case "${gate[i]}" in
    -p) selected+=(-p "${gate[i + 1]}"); i=$((i + 1)) ;;
    --workspace) selected+=(--workspace) ;;
  esac
done
[[ " ${selected[*]} " == *" -p $pkg "* ]] || selected=(-p "$pkg")
args=("${selected[@]}" "${targets[@]}")
lone=1
[[ " ${targets[*]} " == *" --lib "* || " ${targets[*]} " == *" --bins "* ]] && [[ ${#selected[@]} -gt 2 ]] && lone=0
member_tests() {
  if [ "$lone" -eq 1 ]; then cargo test "${cmux_next_gate_args[@]}" "${args[@]}" --locked "$filter"; return; fi
  local built rc=0
  built="$(mktemp /tmp/cmux-next-member-build.XXXXXX.json)"
  cargo test "${cmux_next_gate_args[@]}" "${args[@]}" --locked --no-run --message-format=json-render-diagnostics >"$built" || rc=$?
  if [ "$rc" -eq 0 ]; then
    while IFS=$'\t' read -r version name exe; do
      echo "     Running $exe"
      (cd "${owners[$name]}" && CARGO="$(command -v cargo)" CARGO_MANIFEST_DIR="$PWD" CARGO_PKG_NAME="$name" \
        CARGO_PKG_VERSION="$version" CARGO_CRATE_NAME="${name//-/_}" "$exe" "$filter") || { rc=$?; break; }
    done < <(python3 -I - "$built" "${owner_args[@]}" <<'EOF'
import json, sys
manifests = {path: name for name, path in (a.split("=", 1) for a in sys.argv[2:])}
for line in open(sys.argv[1]):
    m = json.loads(line) if line.startswith("{") else {}
    if m.get("reason") == "compiler-artifact" and m.get("executable") and m["profile"]["test"] and m["manifest_path"] in manifests:
        print(m["package_id"].rsplit("@", 1)[-1].rsplit("#", 1)[-1], manifests[m["manifest_path"]], m["executable"], sep="\t")
EOF
    )
  fi
  rm -f "$built"
  return "$rc"
}
channel="$(sed -n 's/^channel *= *"\([^"]*\)".*/\1/p' rust-toolchain.toml)"
rustup toolchain install "$channel" --profile minimal --component clippy,rustfmt
export CARGO_NET_RETRY=10 CARGO_HTTP_TIMEOUT=120 CARGO_HTTP_MULTIPLEXING=false TMPDIR=/tmp CMUX_GHOSTTY_SRC=""
export GHOSTTY_ZIG_SOURCE=ghostty-next CARGO_INCREMENTAL=0
if [[ -f "$repo/scripts/ci/lib/rust-cache-env.sh" ]]; then
  source "$repo/scripts/ci/lib/rust-cache-env.sh"
  cmux_next_rust_cache_env
fi
source "$repo/scripts/ci/lib/cmux-next-gate-cargo.sh"
cmux_next_gate_cargo
CARGO_BUILD_JOBS="$(env -u CARGO_BUILD_JOBS bash ../scripts/ci/cargo-mem-jobs.sh --gib-per-job 4 \
  --reserve-gib "${CMUX_DAEMON_GIB_PER_RUSTC:-16}" --max 8)"
export CARGO_BUILD_JOBS
if [[ -z "${CARGO_GROUPS_NO_GIANT_LOCK:-}" ]] && command -v flock >/dev/null 2>&1; then
  export CARGO_GROUPS_GIANTS="${CARGO_GROUPS_GIANTS:-acpmux cmux_tui_core cmux_tui}"
  export CARGO_GROUPS_GIANT_LOCK="$(mktemp -d /tmp/cmux-next-giant.XXXXXX)/giant.lock"
  if [[ -z "${CARGO_GROUPS_GIANT_SLOTS:-}" ]]; then
    CARGO_GROUPS_GIANT_SLOTS="$(env -u CARGO_BUILD_JOBS bash ../scripts/ci/cargo-mem-jobs.sh --gib-per-job 32 --max 2 2>/dev/null)"
  fi
  export CARGO_GROUPS_GIANT_SLOTS
  export CARGO_GROUPS_INNER_WRAPPER="${RUSTC_WRAPPER:-}"
  export RUSTC_WRAPPER="$repo/scripts/ci/cargo-giant-lock.sh"
  echo "cmux_next_ tests of $member: giants ($CARGO_GROUPS_GIANTS) compile one at a time"
fi
fit="$(env -u CARGO_BUILD_JOBS bash ../scripts/ci/cargo-mem-jobs.sh 2>/dev/null || true)"
if [[ "$fit" =~ ^[0-9]+$ ]] && ((fit < CARGO_BUILD_JOBS)); then
  echo "cmux_next_ tests: this slot's memory holds CARGO_BUILD_JOBS=$fit"
  export CARGO_BUILD_JOBS=$fit
fi
unset CMUX_ZIG ZIG
../scripts/ci/cmux-tui-test-target.sh restore

# Drill: cargo's own reason for each unit it finds stale, with this machine's CARGO_HOME and with the gate's.
gate_home=/home/runner/work/.cargo-home
drill_probe() {
  local out="/tmp/drill-fp.$1" pid n=0
  setsid env CARGO_BUILD_JOBS=1 CARGO_LOG=cargo::core::compiler::fingerprint=info \
    cargo test "${cmux_next_gate_args[@]}" "${args[@]}" --locked --no-run >"$out" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null && ((n < 600)) && ! grep -qE '^ +Compiling ' "$out"; do sleep 1; n=$((n + 1)); done
  kill -TERM -- "-$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
  echo "drill $1: CARGO_HOME=${CARGO_HOME:-unset}, stopped after $n s; units stale: $(grep -c 'fingerprint dirty for' "$out" || true), with no saved output: $(grep -c 'fingerprint error for' "$out" || true)"
  grep -E 'dirty: [A-Z]' "$out" | sed -E 's/.* dirty: ([A-Za-z]+).*/\1/' | sort | uniq -c | sort -rn | sed "s/^/drill $1 reasons: /" || true
  grep -A1 'fingerprint dirty for' "$out" | grep -v '^--' | cut -c1-420 | head -n 40 | sed "s/^/drill $1 first 20: /" || true
  tail -n 3 "$out" | cut -c1-300 | sed "s/^/drill $1 end: /"
}
if [[ -d target/fast-test/.fingerprint ]]; then
echo "drill: target after the restore: $(du -sm target | cut -f1) MiB"
drill_probe before
export CARGO_HOME="$gate_home"; mkdir -p "$CARGO_HOME"
drill_probe after
fi
home="$(mktemp -d /tmp/acpmux-home.XXXXXX)"
export ACPMUX_HOME="$home" ACPMUX_SOCKET=""
log="$(mktemp /tmp/cmux-next-member-tests.XXXXXX.txt)"
echo "cmux_next_ tests of $member: ${args[*]}"
start=$SECONDS
status=1
oom_kills() { awk '$1 == "oom_kill" { print $2; exit }' "${MEMBER_TESTS_VMSTAT:-/proc/vmstat}" 2>/dev/null || true; }
oom_rerun_done=0
mem_dir="${CARGO_GROUPS_CGROUP_ROOT:-/sys/fs/cgroup}$(awk -F: '$1 == "0" { print $3; exit }' "${CARGO_GROUPS_PROC_CGROUP:-/proc/self/cgroup}" 2>/dev/null || true)"
mem_dir="${mem_dir%/}"; mem_peak=0
mem_sample() {
  local now
  now="$(awk '$1 == "anon" || $1 == "shmem" { b += $2 } END { printf "%d", b / 1073741824 + 0.5 }' "$mem_dir/memory.stat" 2>/dev/null)" || return 0
  if [[ "$now" =~ ^[0-9]+$ ]] && ((now > mem_peak)); then
    mem_peak=$now
    echo "cmux_next_ tests of $member: memory peak $now GiB so far, file cache not counted (CARGO_BUILD_JOBS=$CARGO_BUILD_JOBS)"
  fi
}
mem_watch=""
if [[ -r "$mem_dir/memory.stat" ]]; then
  mem_sample
  (while sleep 5; do mem_sample; done) &
  mem_watch=$!
  trap 'kill "$mem_watch" 2>/dev/null || true' EXIT
fi
for attempt in 1 2 3; do
  oom_before=$(oom_kills)
  set +e
  member_tests 2>&1 | tee "$log"
  status=${PIPESTATUS[0]}
  set -e
  if [ "$status" -ne 0 ] && python3 ../scripts/cmux-next/cargo-locks.py explain "$log"; then break; fi
  if [ "$status" -ne 0 ] && [ "$oom_rerun_done" -eq 0 ] && grep -q 'signal: 9, SIGKILL' "$log"; then
    oom_now=$(oom_kills)
    if [ -z "$oom_before" ] || [ -z "$oom_now" ] || [ "$oom_now" -gt "$oom_before" ]; then
      echo "::warning::cmux_next_ tests of $member: the kernel OOM-killed a rustc (oom_kill ${oom_before:-?} -> ${oom_now:-?}); rerunning once at CARGO_BUILD_JOBS=1, its finished units kept"
      export CARGO_BUILD_JOBS=1 CARGO_GROUPS_GIANT_SLOTS=1
      oom_rerun_done=1
      continue
    fi
  fi
  if [ "$status" -eq 137 ] || { [ "$status" -ne 0 ] && grep -q 'signal: 9, SIGKILL' "$log"; }; then
    echo "::error::the runner killed cargo, rustc or a test (SIGKILL, exit $status; out of memory is the usual cause, not confirmed here) at CARGO_BUILD_JOBS=$CARGO_BUILD_JOBS; not a test failure of $member"
    break
  fi
  if [ "$status" -eq 0 ]; then
    grep -qE 'test result: ok\. [1-9][0-9]* passed' "$log" && break
    echo "::error::cargo test ran no cmux_next_ test of $member (the filter matched nothing)"
    status=1
    break
  fi
  if grep -qE 'test result: FAILED|error(\[E[0-9]+\])?: could not compile|^error\[E[0-9]+\]' "$log" \
    || ! grep -qiE 'spurious network error|failed to download|unable to update registry|failed to (fetch|get|query)|could not resolve host|couldn.t resolve host|connection (reset|refused|timed out)|operation timed out|ssl (connect )?error|http2 error|early eof|download of .* failed|registry index .*(failed|error)' "$log"; then
    echo "::error::cmux_next_ tests of $member failed with a result that is not a Cargo fetch failure; not retrying"
    break
  fi
  [ "$attempt" -lt 3 ] && sleep $((attempt * 10))
done
echo "cmux_next_ tests of $member: cargo test took $((SECONDS - start)) s (exit $status)"
case "$(head -c 300 "$(command -v cargo)" 2>/dev/null | tr -d '\0')" in
  *RUSTC_WRAPPER*sccache*|*sccache*RUSTC_WRAPPER*) sccache --show-stats || true ;;
esac
acpmux="$(command -v acpmux || true)"
[ -z "$acpmux" ] || env -u ACPMUX_SOCKET ACPMUX_HOME="$home" "$acpmux" daemon shutdown --end-agents || true
rm -rf "$home" "$log"
exit "$status"
