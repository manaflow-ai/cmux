#!/usr/bin/env bash
# Detector: a runner refused by the disk floor is named, with its free GiB, in the error and the step summary.
# On 2026-12-08 three daemon-test runs died on runner disk and the run page never said which runner.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
summary="$work/summary.md"
# A copy in a scratch repo layout: floor removes <repo>/cmux-tui/target, which must never be a real checkout's.
mkdir -p "$work/fake/scripts/ci" "$work/fake/cmux-tui" "$work/tmp"
cp "$repo/scripts/ci/cmux-tui-test-target.sh" "$work/fake/scripts/ci/"
status=0
env -u CARGO_TARGET_DIR GITHUB_ACTIONS=true GITHUB_REPOSITORY=manaflow-ai/cmux RUNNER_NAME=test-runner-7 GITHUB_STEP_SUMMARY="$summary" \
  CMUX_TUI_TEST_TARGET_BUILD_FLOOR_GIB=999999999 CMUX_TUI_TEST_TARGET_HARD_FLOOR_GIB=999999999 TMPDIR="$work/tmp" \
  bash "$work/fake/scripts/ci/cmux-tui-test-target.sh" floor >"$work/out" 2>"$work/err" || status=$?
fail() { echo "FAIL: $*"; echo "--- stderr"; cat "$work/err"; exit 1; }
[[ $status -ne 0 ]] || fail "floor passed under an impossible floor"
grep -q '^::error title=runner disk under the floor on test-runner-7::runner test-runner-7 refused: [0-9]* GiB free here' "$work/err" \
  || fail "the error does not name the runner and its free GiB"
grep -q 'retry lands elsewhere' "$work/err" && fail "the error still claims a retry lands elsewhere"
grep -q 'runner test-runner-7 refused' "$summary" || fail "the step summary does not name the runner"
echo "PASS: floor refusal names runner and free GiB"

# Elastic runners mount /tmp as a 20 GiB tmpfs while RUNNER_TEMP sits on the large workspace disk.
# When TMPDIR is unset, restore must pick RUNNER_TEMP if it has more free space than /tmp and pass it as TMPDIR.
mkdir -p "$work/bin" "$work/runner_temp" "$work/small_tmp" "$work/fake/cmux-tui"
printf '[toolchain]\nchannel = "1.95.0"\n' > "$work/fake/cmux-tui/rust-toolchain.toml"
: > "$work/fake/scripts/ci/zig-tarballs.sha256"
cat > "$work/bin/df" <<'DFEOF'
#!/usr/bin/env bash
last=""
for arg in "$@"; do last="$arg"; done
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
case "$last" in
  /tmp|/tmp/|"$SMALL_TMP"|"$SMALL_TMP"/*)
    echo "tmpfs 20971520 0 20971520 0% /tmp" ;;
  *)
    echo "/dev/nvme0 524288000 0 419430400 0% /cache" ;;
esac
DFEOF
cat > "$work/fake/scripts/ci/timeout.sh" <<'TEOF'
#!/usr/bin/env bash
shift
exec "$@"
TEOF
cat > "$work/fake/scripts/ci/r2-cache.sh" <<'REOF'
#!/usr/bin/env bash
printf '%s\n' "${TMPDIR:-}" > "$R2_SEEN_TMPDIR"
mkdir -p "$2/debug"
REOF
chmod +x "$work/bin/df" "$work/fake/scripts/ci/timeout.sh" "$work/fake/scripts/ci/r2-cache.sh"

seen_file="$work/seen-tmpdir"
env -u TMPDIR -u CARGO_TARGET_DIR -u CMUX_TUI_TEST_TARGET_MIN_FREE_GIB \
  PATH="$work/bin:$PATH" SMALL_TMP="$work/small_tmp" \
  GITHUB_ACTIONS=true GITHUB_REPOSITORY=manaflow-ai/cmux \
  RUNNER_TEMP="$work/runner_temp" R2_SEEN_TMPDIR="$seen_file" \
  bash "$work/fake/scripts/ci/cmux-tui-test-target.sh" restore >"$work/out2" 2>"$work/err2"
[[ "$(cat "$seen_file" 2>/dev/null || true)" == "$work/runner_temp" ]] || {
  echo "FAIL: restore did not pass RUNNER_TEMP as TMPDIR (got: $(cat "$seen_file" 2>/dev/null || true))"
  cat "$work/out2" "$work/err2"
  exit 1
}

# Explicit TMPDIR must still be honored even when RUNNER_TEMP has more space.
rm -rf "$work/fake/cmux-tui/target" "$seen_file"
env -u CARGO_TARGET_DIR -u CMUX_TUI_TEST_TARGET_MIN_FREE_GIB \
  PATH="$work/bin:$PATH" SMALL_TMP="$work/small_tmp" \
  GITHUB_ACTIONS=true GITHUB_REPOSITORY=manaflow-ai/cmux \
  TMPDIR="$work/small_tmp" RUNNER_TEMP="$work/runner_temp" R2_SEEN_TMPDIR="$seen_file" \
  bash "$work/fake/scripts/ci/cmux-tui-test-target.sh" restore >"$work/out3" 2>"$work/err3"
grep -Fq "400 GiB free here, 20 GiB in $work/small_tmp; under 30" "$work/out3" || {
  echo "FAIL: explicit TMPDIR was not honored"
  cat "$work/out3" "$work/err3"
  exit 1
}
[[ ! -e "$seen_file" ]] || { echo "FAIL: r2-cache.sh should not have run when explicit TMPDIR is under 30 GiB"; exit 1; }
echo "PASS: restore picks RUNNER_TEMP over small /tmp and honors explicit TMPDIR"

# A target over the size cap saves nothing: a third-party-only save took the hour's key and every restore that
# hour rebuilt the workspace cold (job 151076962237 saved 2.7 GB of a 36 GiB target, 2026-12-13).
rm -rf "$work/fake/cmux-tui/target"
mkdir -p "$work/fake/cmux-tui/target/debug/.fingerprint/acpmux-1"
printf '#!/usr/bin/env bash\nexit 22\n' > "$work/bin/curl"
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/bin/cargo"
printf '#!/usr/bin/env bash\nprintf "%%s\\t%%s\\n" 37748736 "${@: -1}"\n' > "$work/bin/du"
cat > "$work/fake/scripts/ci/r2-cache.sh" <<'REOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$R2_CALLS"
REOF
chmod +x "$work/bin/curl" "$work/bin/cargo" "$work/bin/du" "$work/fake/scripts/ci/r2-cache.sh"
calls="$work/r2-calls"
env -u CARGO_TARGET_DIR -u CMUX_TUI_TEST_TARGET_MAX_GIB \
  PATH="$work/bin:$PATH" GITHUB_ACTIONS=true GITHUB_REPOSITORY=manaflow-ai/cmux \
  GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/feat-cmux-next GITHUB_STEP_SUMMARY="$summary" \
  TMPDIR="$work/tmp" R2_CALLS="$calls" \
  bash "$work/fake/scripts/ci/cmux-tui-test-target.sh" save >"$work/out4" 2>"$work/err4"
[[ ! -e "$calls" ]] || { echo "FAIL: an over-cap target reached r2-cache.sh: $(cat "$calls")"; cat "$work/out4" "$work/err4"; exit 1; }
grep -Fq "the target is 36 GiB, over 28: nothing saved" "$work/out4" || { echo "FAIL: no refusal line"; cat "$work/out4" "$work/err4"; exit 1; }
grep -Fq "save_refused_over_cap" "$summary" || { echo "FAIL: the refusal is not in the step summary"; exit 1; }
[[ -d "$work/fake/cmux-tui/target/debug/.fingerprint/acpmux-1" ]] || { echo "FAIL: the refusal stripped the workspace build"; exit 1; }
echo "PASS: an over-cap target saves nothing"
