#!/usr/bin/env bash
# interaction-latency-linux.sh prebuilds the shared agent pane once when >= 2 pane-using interactions are planned,
# skips prebuild when < 2 or CMUX_BENCH_PANE_DIR is already set, and fails open if prebuild fails.
set -euo pipefail

root="$(cd "$(dirname "$0")/../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/interaction-latency-shared.XXXXXX")"
trap 'rm -rf "$work"' EXIT
sed -n '/^# >>> shared-pane-prebuild/,/^# <<< shared-pane-prebuild/p' \
  "$root/scripts/measure/interaction-latency-linux.sh" > "$work/helpers.sh"
grep -q '^prebuild_shared_pane()' "$work/helpers.sh" || { echo "FAIL: missing helper block"; exit 1; }

mkdir -p "$work/repo/webviews/bench/support" "$work/bin"
: > "$work/repo/webviews/bench/support/prebuild.ts"
cat > "$work/bin/bun" <<'BUN'
#!/usr/bin/env bash
echo "$@" >> "${FAKE_BUN_LOG:?}"
if [[ "${FAKE_BUN_FAIL:-0}" == 1 ]]; then exit 1; fi
touch "$3/.shared-build-done"
BUN
chmod +x "$work/bin/bun"

# 1. Fewer than 2 pane interactions: skips prebuild
(
  unset CMUX_BENCH_PANE_DIR
  export PATH="$work/bin:$PATH" FAKE_BUN_LOG="$work/log1"
  # shellcheck disable=SC1091
  source "$work/helpers.sh"
  [[ "$(count_pane_interactions "agent_activity,chat_open,markdown_viewer")" == 1 ]]
  prebuild_shared_pane "agent_activity,chat_open,markdown_viewer" "$work/repo" "$work/w1"
  [[ -z "${CMUX_BENCH_PANE_DIR:-}" && ! -e "$work/log1" ]] || { echo "FAIL: prebuilt for <2 pane interactions"; exit 1; }
)

# 2. >= 2 pane interactions: prebuilds once and exports CMUX_BENCH_PANE_DIR
(
  unset CMUX_BENCH_PANE_DIR
  export PATH="$work/bin:$PATH" FAKE_BUN_LOG="$work/log2"
  # shellcheck disable=SC1091
  source "$work/helpers.sh"
  [[ "$(count_pane_interactions "chat_open,chat_switch,transcript_replay,markdown_viewer")" == 3 ]]
  prebuild_shared_pane "chat_open,chat_switch,transcript_replay,markdown_viewer" "$work/repo" "$work/w2"
  [[ "$CMUX_BENCH_PANE_DIR" == "$work/w2/shared-pane" ]] || { echo "FAIL: CMUX_BENCH_PANE_DIR not exported"; exit 1; }
  [[ -f "$CMUX_BENCH_PANE_DIR/.shared-build-done" ]] || { echo "FAIL: missing done marker"; exit 1; }
  [[ "$(wc -l < "$work/log2" | tr -d ' ')" == 1 ]] || { echo "FAIL: expected 1 prebuild invocation"; exit 1; }
)

# 3. Prebuild failure fails open with CMUX_BENCH_PANE_DIR unset
(
  unset CMUX_BENCH_PANE_DIR
  export PATH="$work/bin:$PATH" FAKE_BUN_LOG="$work/log3" FAKE_BUN_FAIL=1
  # shellcheck disable=SC1091
  source "$work/helpers.sh"
  prebuild_shared_pane "chat_open,chat_switch" "$work/repo" "$work/w3" 2>/dev/null
  [[ -z "${CMUX_BENCH_PANE_DIR:-}" && ! -d "$work/w3/shared-pane" ]] || { echo "FAIL: did not clean up on failure"; exit 1; }
)

# 4. Existing CMUX_BENCH_PANE_DIR is preserved
(
  export CMUX_BENCH_PANE_DIR="$work/preset" PATH="$work/bin:$PATH" FAKE_BUN_LOG="$work/log4"
  # shellcheck disable=SC1091
  source "$work/helpers.sh"
  prebuild_shared_pane "chat_open,chat_switch" "$work/repo" "$work/w4"
  [[ "$CMUX_BENCH_PANE_DIR" == "$work/preset" && ! -e "$work/log4" ]] || { echo "FAIL: overrode CMUX_BENCH_PANE_DIR"; exit 1; }
)

echo "PASS interaction-latency-shared-builds"
