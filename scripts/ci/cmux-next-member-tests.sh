#!/usr/bin/env bash
# One big member's cmux_next_ daemon tests on the pull request: ci/steps.toml's cmux-next-acpmux,
# cmux-next-tui-core and cmux-next-tui steps. The same cargo test the post-merge gate (cmux-next-daemon-tests) runs for
# that member, with the gate's build env, so the gate's saved target (scripts/ci/cmux-tui-test-target.sh, from the last
# feat-cmux-next push) is fresh here and only what the pull request changed compiles.
#
#   scripts/ci/cmux-next-member-tests.sh MEMBER_DIR     (MEMBER_DIR under cmux-tui/, e.g. crates/acpmux)
#   scripts/ci/cmux-next-member-tests.sh MEMBER_DIR TEST FILTER
#                                         one of the member's gate test targets only, and only the gate tests whose
#                                         path holds FILTER (FILTER starts within cmux_next_'s module path, e.g.
#                                         `it idle_wakeups::cmux_next_`: ci/steps.toml cmux-next-idle-wakeups)
#
# Fails when a test fails, when nothing compiles, and when the filter runs no test (as the gate does). A recognized
# Cargo fetch failure is retried twice, as in the gate.
# bash32-parse: skip (the step table's linux job runs it; declare -A)
set -euo pipefail
member="${1:?usage: $0 MEMBER_DIR [TEST FILTER]}"
only_test="${2:-}"
filter="${3:-cmux_next_}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo/cmux-tui"
read -r -a args < <(printf '%s\n' "$(../scripts/ci/cmux-next-daemon-test-packages.sh "$member")")
if [[ -n "$only_test" ]]; then
  # The gate's own target only, so the gate's saved target covers it and a red here is a red there.
  [[ " ${args[*]} " == *" --test $only_test "* ]] || { echo "::error::$member's gate targets (${args[*]}) have no --test $only_test"; exit 2; }
  [[ "$filter" == *cmux_next_* ]] || { echo "::error::filter $filter selects tests the gate does not run (it holds no cmux_next_)"; exit 2; }
fi
# Fail-open cross-commit prismd L1 AC check BEFORE the whole-workspace package scan, multi-GiB R2 test-target restore,
# and cargo compile.
member_prism_state="$(mktemp -t member-tests-prism-state.XXXXXX)"
if [[ -f "$repo/scripts/ci/cargo_test_verdict.py" ]] \
    && python3 -I "$repo/scripts/ci/cargo_test_verdict.py" prism-check \
      --repo "$repo" --mode member-tests --extra "${member}|${only_test}|${filter}" \
      --state "$member_prism_state"; then
  echo "cmux_next_ tests of $member: reused verified pass from prismd L1 AC"
  rm -f "$member_prism_state"
  exit 0
fi
# Select the gate's packages, not the member's alone: cargo resolves features over the packages one command names, and
# one member alone gives 27 (cmux-tui), 67 (cmux-tui-core) or 82 (acpmux) crates, proc-macro2 (span-locations), syn
# and num-traits among them, other features than the gate's 10-package command, other hashes, so a "hit" on the gate's
# saved target still rebuilt it: cargo test took 1665-2410 s (cmux-tui `it`, 46 landing heads in 6 h, 2026-11-28
# 05-11Z, 1,768 runner-min; jobs 140885307870, 140948193539), 2162 s (cmux-tui, job 140926948698), 1613-1620 s
# (cmux-tui-core, jobs 140926948698, 140911041297) and 1048 s (acpmux, job 140900588167).
# Likewise for only_test: `--test NAME` builds only the named packages' NAME targets under the gate's unified features.
pkg="${args[1]}"
if [[ -n "$only_test" ]]; then
  targets=(--test "$only_test")
else
  targets=("${args[@]:2}")
fi
# The member and any member the package script names beside it (`-p cmux-tui-lib`: it builds cmux-tui's sources as its
# [lib], #60340): their test binaries are the member's tests.
declare -A owners=(["$pkg"]="$repo/cmux-tui/$member")
need_owner_scan=0
for ((i = 0; i < ${#targets[@]}; i++)); do
  [[ "${targets[i]}" == -p ]] && { need_owner_scan=1; break; }
done
if (( need_owner_scan == 1 )); then
  declare -A crate_dirs=()
  while IFS=$'\t' read -r cname cdir; do
    [[ -n "$cname" ]] && crate_dirs["$cname"]="$cdir"
  done < <(awk '
    FNR == 1 { found = 0 }
    !found && /^name *= *"[^"]*"/ {
      line = $0
      sub(/^name *= *"/, "", line)
      sub(/".*/, "", line)
      dir = FILENAME
      sub(/\/Cargo\.toml$/, "", dir)
      print line "\t" dir
      found = 1
    }
  ' "$repo"/cmux-tui/crates/*/Cargo.toml 2>/dev/null)
  for ((i = 0; i < ${#targets[@]}; i++)); do
    [[ "${targets[i]}" == -p ]] || continue
    extra_pkg="${targets[i + 1]}"
    [[ -n "${crate_dirs[$extra_pkg]:-}" ]] && owners["$extra_pkg"]="${crate_dirs[$extra_pkg]}"
  done
fi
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
if [[ -n "$only_test" ]]; then
  (( ${#selected[@]} > 0 )) || selected=(--workspace)  # the gate's own fallback when it cannot name its packages
else
  [[ " ${selected[*]} " == *" -p $pkg "* ]] || selected=(-p "$pkg")
fi
args=("${selected[@]}" "${targets[@]}")
# `--test NAME` builds only the selected packages that declare NAME (`it` is cmux-tui's alone), so cargo test runs the
# member's tests. `--lib`/`--bins` would select every package's, so then the gate's packages build (--no-run) and only
# the member's test binaries run, as cargo test runs them: from the member's directory, with its CARGO_* env.
lone=1
[[ " ${targets[*]} " == *" --lib "* || " ${targets[*]} " == *" --bins "* ]] && [[ ${#selected[@]} -gt 2 ]] && lone=0
member_tests() {
  if [ "$lone" -eq 1 ]; then cargo test "${args[@]}" --locked "$filter"; return; fi
  local built rc=0
  built="$(mktemp /tmp/cmux-next-member-build.XXXXXX.json)"
  cargo test "${args[@]}" --locked --no-run --message-format=json-render-diagnostics >"$built" || rc=$?
  if [ "$rc" -eq 0 ]; then
    while IFS=$'\t' read -r version name exe; do
      echo "     Running $exe"
      (cd "${owners[$name]}" && CARGO="$(command -v cargo)" CARGO_MANIFEST_DIR="$PWD" CARGO_PKG_NAME="$name" \
        CARGO_PKG_VERSION="$version" CARGO_CRATE_NAME="${name//-/_}" "$exe" "$filter") || { rc=$?; break; }
    done < <(python3 -I - "$built" "${owner_args[@]}" <<'EOF'
import json, sys
# NAME=MANIFEST pairs: the member, and the member that builds its sources as its [lib] (cmux-tui-lib for cmux-tui).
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
if ! { [[ -x "$(rustup which --toolchain "$channel" cargo 2>/dev/null || true)" ]] \
    && [[ -x "$(rustup which --toolchain "$channel" clippy-driver 2>/dev/null || true)" ]] \
    && [[ -x "$(rustup which --toolchain "$channel" rustfmt 2>/dev/null || true)" ]]; }; then
  rustup toolchain install "$channel" --profile minimal --component clippy,rustfmt
fi
# cmux-next-daemon-tests' env, word for word: the saved target's fingerprints hold it.
# Only move TMPDIR off /tmp when stray /tmp/.git exists on a polluted host; always set GIT_CEILING_DIRECTORIES
# (not in rustc fingerprints) so git discovery inside tests never climbs into /tmp/.git.
member_tmp_base="${CMUX_MEMBER_TESTS_TMP_BASE:-/tmp}"
member_tmp_fallback="${CMUX_MEMBER_TESTS_TMP_FALLBACK:-/var/tmp}"
member_tmpdir="$member_tmp_base"
if [[ -e "$member_tmp_base/.git" ]]; then
  echo "::warning::cmux_next_ tests of $member: stray $member_tmp_base/.git found on host; using clean temp parent when available" >&2
  if [[ -d "$member_tmp_fallback" && -w "$member_tmp_fallback" && ! -e "$member_tmp_fallback/.git" ]]; then
    member_tmpdir="$member_tmp_fallback"
  fi
fi
member_git_ceiling="/tmp:/var/tmp"
if [[ "$member_tmp_base" != "/tmp" && "$member_tmp_base" != "/var/tmp" ]]; then
  member_git_ceiling="${member_tmp_base%/}:$member_git_ceiling"
fi
export CARGO_NET_RETRY=10 CARGO_HTTP_TIMEOUT=120 CARGO_HTTP_MULTIPLEXING=false TMPDIR="$member_tmpdir" CMUX_GHOSTTY_SRC=""
export GIT_CEILING_DIRECTORIES="${GIT_CEILING_DIRECTORIES:+${GIT_CEILING_DIRECTORIES}:}$member_git_ceiling"
export GHOSTTY_ZIG_SOURCE=ghostty-next CARGO_INCREMENTAL=0
if [[ -f "$repo/scripts/ci/lib/rust-cache-env.sh" ]]; then
  # shellcheck source=scripts/ci/lib/rust-cache-env.sh
  source "$repo/scripts/ci/lib/rust-cache-env.sh"
  cmux_next_rust_cache_env
fi
# Two rustc at once, when the slot's memory holds 16 GiB for each: at a fixed -j2 a 24 GiB pool slot had both the
# acpmux and cmux-tui-core rustc SIGKILLed (PR pipeline runs 46151362183, 46159118214). The job count is not part of
# a fingerprint, so the saved target stays fresh.
CARGO_BUILD_JOBS="$(env -u CARGO_BUILD_JOBS bash ../scripts/ci/cargo-mem-jobs.sh --gib-per-job "${CMUX_DAEMON_GIB_PER_RUSTC:-16}" --max 2)"
export CARGO_BUILD_JOBS
# The workspace's heaviest rustc compile one at a time (scripts/ci/cargo-giant-lock.sh, as cargo-groups.sh does when
# capped). Even two jobs let acpmux (over 10.6 GB at opt-level 0) and cmux-tui-core (5.3 GB), or cmux-tui's
# lib started on acpmux's metadata, compile at once, and the kernel SIGKILLed acpmux's rustc on the 14-16 GiB pr pipeline
# / linux runners: cmux-next-idle-wakeups in runs 46170006062 (both attempts) and 46174703227 (cmux#64797, cmux#64815).
# A wrapper leaves flags and outputs as they were, so the saved target's fingerprints still hold. CARGO_GROUPS_GIANTS
# overrides the crates; CARGO_GROUPS_NO_GIANT_LOCK=1 turns it off.
if [[ -z "${CARGO_GROUPS_NO_GIANT_LOCK:-}" ]] && command -v flock >/dev/null 2>&1; then
  export CARGO_GROUPS_GIANTS="${CARGO_GROUPS_GIANTS:-acpmux cmux_tui_core cmux_tui}"
  export CARGO_GROUPS_GIANT_LOCK="$(mktemp -d /tmp/cmux-next-giant.XXXXXX)/giant.lock"
  # As many giants at once as the cargo jobs, when the memory holds 16 GiB for each (cargo-mem-jobs.sh sized the jobs
  # by that already): one at a time only where it does not.
  export CARGO_GROUPS_GIANT_SLOTS="${CARGO_GROUPS_GIANT_SLOTS:-$CARGO_BUILD_JOBS}"
  export CARGO_GROUPS_INNER_WRAPPER="${RUSTC_WRAPPER:-}"
  export RUSTC_WRAPPER="$repo/scripts/ci/cargo-giant-lock.sh"
  echo "cmux_next_ tests of $member: giants ($CARGO_GROUPS_GIANTS) compile one at a time"
fi
# MEM_FIT_JOBS: start at the job count this slot's memory holds (cargo-mem-jobs.sh, 6 GiB a job) when that is under 2.
# The job count is not in rustc's fingerprints, so the saved target still covers it. At 2 jobs on a small slot the
# acpmux and cmux-tui-core rustc OOM'd side by side, and the one-job rerun after the kill then ran past the step's
# 2700 s (cmux#65293 run 46176617995 job 141076778482): the time spent before the kill is wasted.
if (( CARGO_BUILD_JOBS > 1 )); then
  fit="$(env -u CARGO_BUILD_JOBS bash ../scripts/ci/cargo-mem-jobs.sh 2>/dev/null || true)"
  if [[ "$fit" =~ ^[0-9]+$ ]] && ((fit < CARGO_BUILD_JOBS)); then
    echo "cmux_next_ tests: this slot's memory holds CARGO_BUILD_JOBS=$fit"
    export CARGO_BUILD_JOBS=$fit
  fi
fi
if [[ -z "${RUST_TEST_THREADS:-}" ]]; then
  member_test_threads="${CMUX_MEMBER_TEST_THREADS:-${CARGO_BUILD_JOBS:-8}}"
  if ! [[ "$member_test_threads" =~ ^[0-9]+$ ]]; then
    member_test_threads=8
  elif (( member_test_threads < 2 )); then
    member_test_threads=2
  elif (( member_test_threads > 8 )); then
    member_test_threads=8
  fi
  export RUST_TEST_THREADS="$member_test_threads"
fi
unset CMUX_ZIG ZIG
../scripts/ci/cmux-tui-test-target.sh restore
home="$(mktemp -d /tmp/acpmux-home.XXXXXX)"
export ACPMUX_HOME="$home" ACPMUX_SOCKET=""
log="$(mktemp /tmp/cmux-next-member-tests.XXXXXX.txt)"
echo "cmux_next_ tests of $member: ${args[*]}"
start=$SECONDS
status=1
# oom_kills: the kernel's OOM kill count (/proc/vmstat oom_kill), or nothing off Linux (cargo-groups.sh's reader).
oom_kills() { awk '$1 == "oom_kill" { print $2; exit }' "${MEMBER_TESTS_VMSTAT:-/proc/vmstat}" 2>/dev/null || true; }
oom_rerun_done=0
for attempt in 1 2 3; do
  oom_before=$(oom_kills)
  # set -e would end the script on a failing pipeline: keep it off for the test so the retry, the timing line and the
  # daemon cleanup below still run.
  set +e
  member_tests 2>&1 | tee "$log"
  status=${PIPESTATUS[0]}
  set -e
  if [ "$status" -ne 0 ] && python3 ../scripts/cmux-next/cargo-locks.py explain "$log"; then break; fi
  # OOM_RERUN_ONE_JOB: acpmux (936k lines) and cmux-tui-core (674k) compile at once when a change reaches both (a
  # Cargo.lock change does), and at CARGO_BUILD_JOBS=2 their two rustc outgrow a w4b pool slot's memory: the kernel
  # SIGKILLed the acpmux rustc twice on cmux#59165 (run 46165310642, jobs 141041525983 and 141052004120, 2026-11-28),
  # and "could not compile" below read it as a compile error. cargo lets the survivor finish, so one rerun at one job
  # keeps its units and compiles the killed crate alone (cargo-groups.sh's OOM_RERUN_ALONE). Once; a second kill fails.
  # It runs before the SIGKILL error below, which breaks on any SIGKILL (cmux#65020 put that break ahead of this rerun
  # and left it unreachable: 6 false reds on 11-28/29 that passed on rerun).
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
# End the daemon of this home and its agents, then delete the home (a path this script made).
acpmux="$(command -v acpmux || true)"
[ -z "$acpmux" ] || env -u ACPMUX_SOCKET ACPMUX_HOME="$home" "$acpmux" daemon shutdown --end-agents || true
rm -rf "$home" "$log"
if [[ "$status" -eq 0 && -s "$member_prism_state" && -f "$repo/scripts/ci/cargo_test_verdict.py" ]]; then
  python3 -I "$repo/scripts/ci/cargo_test_verdict.py" prism-record --repo "$repo" --state "$member_prism_state" >/dev/null 2>&1 || true
fi
rm -f "$member_prism_state"
exit "$status"
