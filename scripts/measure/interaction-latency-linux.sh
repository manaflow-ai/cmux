#!/usr/bin/env bash
# The nightly interaction latency benches on an exclusive build-fleet Linux worker (.github/workflows/
# nightly-interaction-latency.yml), not on a cmux-linux runner. The pool packs two runners onto each 8-vCPU VM
# (skills/infra/linux-runner-pool), so a bench shared about 4 vCPUs with another job: there Playwright's WebKit drew
# its fastest frame in 37 ms, and composer typing read 117 ms at p99 (run 46074259108). The same commit on an
# exclusive 32-vCPU worker read 17 ms (fleet job 755fb9d831f5445af002c99f), and a bare contenteditable on 4 pinned
# CPUs reads 30-39 ms at p99 against 16 ms with all of them. The perf cron's Linux parts run on these workers for
# the same reason (scripts/measure/perf-cron-linux.sh).
#   cmux-ci run --class exclusive --measurement --os linux --label measure \
#     --script scripts/measure/interaction-latency-linux.sh --ref SHA --arg=interactions=KEY,KEY \
#     --artifact artifacts/interaction-latency/results.json
# KEY is an interaction of scripts/ci/nightly_interaction_latency.py (INTERACTIONS). The one artifact is its `run`
# command's results.json, which the workflow's `report` step reads as if the runner job had run the benches.
# head=SHA (40 hex) benches that commit's webviews/ and nightly_interaction_latency.py from a worktree of its own,
# with this script and its artifact path from the step's ref: the measurement list runs an unlisted scripts/measure
# script only at a feat-cmux-next or main commit ("is not on the measurement list"), so a PR's bench change or A/B
# arms could not reach the exclusive worker the nightly reads (composer typing L0/L3, run 46142019929).
# Exit 0 when results.json was written (a failed bench is in it), 1 when it was not.
set -uo pipefail
interactions=""
head_sha=""
for arg in "$@"; do
  case "$arg" in
    interactions=*) interactions="${arg#interactions=}" ;;
    head=*) head_sha="${arg#head=}" ;;
    *) echo "interaction-latency-linux.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
[ -n "$interactions" ] || { echo "usage: interaction-latency-linux.sh interactions=KEY[,KEY...] [head=SHA]" >&2; exit 2; }
if [ -n "$head_sha" ] && ! [[ "$head_sha" =~ ^[0-9a-f]{40}$ ]]; then
  echo "interaction-latency-linux.sh: head= takes a full 40-hex commit sha, not $head_sha" >&2; exit 2
fi
root="$(git rev-parse --show-toplevel)"
cd "$root" || exit 2
cache="${CMUX_CI_CACHE_DIR:-$HOME/.cache/cmux-ci}"
tools="$cache/tools"
out="$root/artifacts/interaction-latency"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$out"

echo "interaction-latency-linux.sh: $(hostname) nproc=$(nproc) load $(cut -d' ' -f1-3 /proc/loadavg)"

# The tree the benches run from: this checkout, or head='s commit in a worktree under $work.
bench_root="$root"
bench_head="$(git rev-parse HEAD)"
if [ -n "$head_sha" ]; then
  # shellcheck source=scripts/measure/fetch-commit.sh
  source "$root/scripts/measure/fetch-commit.sh"
  measure_fetch_commit "$root" "$head_sha" || exit 1
  git -C "$root" worktree add -q --detach "$work/head" "$head_sha" || exit 1
  trap 'git -C "$root" worktree remove --force "$work/head" >/dev/null 2>&1; rm -rf "$work"' EXIT
  bench_root="$work/head"
  bench_head="$head_sha"
fi
echo "interaction-latency-linux.sh: head=$bench_head script=$(git rev-parse HEAD)"
cd "$bench_root" || exit 2

# The pinned bun, beside the cache as perf-cron-linux.sh keeps it.
bun_pin="$(python3 -I scripts/webviews_bun_version.py webviews/package.json)" || exit 1
if [ "$(bun --version 2>/dev/null || true)" != "$bun_pin" ]; then
  if [ ! -x "$tools/bun-$bun_pin/bin/bun" ]; then
    mkdir -p "$tools"
    curl -fsSL https://bun.sh/install | BUN_INSTALL="$tools/bun-$bun_pin" bash -s "bun-v$bun_pin" || exit 1
  fi
  export PATH="$tools/bun-$bun_pin/bin:$PATH"
fi
(cd webviews && bash ../scripts/ci/bun-install.sh --frozen-lockfile) || exit 1

# node for node_modules/.bin/playwright (`#!/usr/bin/env node`): the pool's own, else bun (perf-cron-linux.sh).
if ! command -v node >/dev/null 2>&1; then
  mkdir -p "$work/node-bin"
  node_bin=""
  for candidate in /opt/node-v*/bin/node; do [ -x "$candidate" ] && node_bin="$candidate"; done
  [ -n "$node_bin" ] || node_bin="$(command -v bun)" || exit 1
  ln -sfn "$node_bin" "$work/node-bin/node"
  export PATH="$work/node-bin:$PATH"
fi

# Playwright's WebKit with its system libraries, and the system Chrome, as the runner job's "Install Playwright".
playwright_version="$(cd webviews && python3 -I -c 'import json; print(json.load(open("package.json"))["devDependencies"]["playwright"])' 2>/dev/null || echo unknown)"
export PLAYWRIGHT_BROWSERS_PATH="$cache/playwright-$playwright_version"
# .github/scripts, as the runner job's step: scripts/ci/playwright-install.sh is only in the ci-stable overlay, which a
# fleet worker's checkout does not have, so every fleet step exited 1 here and the benches ran on the gateway runner.
(cd webviews && bash "$root/.github/scripts/playwright-install.sh" webkit) || exit 1
chrome_out="$(cd webviews && "$bench_root/scripts/ci/ensure-system-chrome.sh")" || exit 1
printf '%s\n' "$chrome_out"
shell_line="$(printf '%s\n' "$chrome_out" | grep '^CMUX_CHROME_HEADLESS_SHELL=' | tail -1 || true)"
[ -n "$shell_line" ] && export CMUX_CHROME_HEADLESS_SHELL="${shell_line#CMUX_CHROME_HEADLESS_SHELL=}"

# >>> shared-pane-prebuild (scripts/measure/tests/interaction-latency-shared-builds.test.sh runs these)
# nightly_interaction_latency.py invokes `web-ui-suite.ts --only <bench>` once per interaction, so web-ui-suite's
# own multi-bench sharedBuilds() never runs and every pane bench (chat_open, chat_switch, thread_rail_jump,
# tool_call_burst, transcript_replay) rebuilt the production Vite pane (~24 s each). Prebuild it once here when
# two or more pane-using interactions are planned; web-ui-suite inherits process.env into each child bench.
count_pane_interactions() {
  local list="$1" key count=0 old_ifs="$IFS"
  IFS=,
  for key in $list; do
    case "$key" in
      chat_open|chat_switch|thread_rail_jump|tool_call_burst|transcript_replay) count=$((count + 1)) ;;
    esac
  done
  IFS="$old_ifs"
  printf '%s\n' "$count"
}

prebuild_shared_pane() {
  local list="$1" repo_root="$2" work_dir="$3" pane_count pane_dir
  [[ -z "${CMUX_BENCH_PANE_DIR:-}" ]] || return 0
  pane_count="$(count_pane_interactions "$list")"
  (( pane_count >= 2 )) || return 0
  [[ -f "$repo_root/webviews/bench/support/prebuild.ts" ]] || return 0
  pane_dir="$work_dir/shared-pane"
  mkdir -p "$pane_dir"
  if (cd "$repo_root/webviews" && bun bench/support/prebuild.ts pane "$pane_dir") \
    && [[ -f "$pane_dir/.shared-build-done" ]]; then
    export CMUX_BENCH_PANE_DIR="$pane_dir"
    echo "interaction-latency-linux.sh: reusing shared pane build across $pane_count interactions"
  else
    rm -rf "$pane_dir"
    echo "interaction-latency-linux.sh: shared pane prebuild failed; each bench will build its own" >&2
  fi
}
# <<< shared-pane-prebuild

# The plan the runner job made, rebuilt from its interaction keys in its order.
python3 -I - "$interactions" "$bench_head" "$work/plan.json" <<'PY' || exit 1
import json, sys
sys.path.insert(0, "scripts/ci")
import nightly_interaction_latency as nil
keys, head, dest = sys.argv[1].split(","), sys.argv[2], sys.argv[3]
unknown = [k for k in keys if k not in nil.INTERACTIONS]
if unknown:
    sys.exit(f"interaction-latency-linux.sh: unknown interactions {unknown}")
json.dump({"schema": nil.SCHEMA, "head": head, "run": [{"key": k, "bench": nil.INTERACTIONS[k][0]} for k in keys]},
          open(dest, "w"))
PY
# nightly_interaction_latency.py invokes web-ui-suite.ts --only <bench> once per planned interaction, which
# bypasses web-ui-suite's multi-bench sharedBuilds(). When 2+ planned benches consume the shared agent pane
# (CMUX_BENCH_PANE_DIR), prebuild it once here so each pane bench skips a ~24s Vite rebuild.
if [ -z "${CMUX_BENCH_PANE_DIR:-}" ] && [ -f webviews/bench/support/prebuild.ts ] && python3 -I - "$work/plan.json" <<'PANE_PY'
import json, sys
PANE_BENCHES = {"chat-open", "chat-switch", "thread-rail-jump", "tool-call-burst", "transcript-replay"}
plan = json.load(open(sys.argv[1]))
n = sum(1 for item in plan.get("run") or [] if item.get("bench") in PANE_BENCHES)
sys.exit(0 if n >= 2 else 1)
PANE_PY
then
  mkdir -p "$work/shared-pane"
  if (cd webviews && bun bench/support/prebuild.ts pane "$work/shared-pane"); then
    export CMUX_BENCH_PANE_DIR="$work/shared-pane"
  else
    echo "interaction-latency-linux.sh: shared pane prebuild failed; benches will build their own" >&2
  fi
fi
prebuild_shared_pane "$interactions" "$bench_root" "$work"
python3 -I scripts/ci/nightly_interaction_latency.py run --plan "$work/plan.json" --webviews webviews --out "$out"
[ -f "$out/results.json" ] || { echo "interaction-latency-linux.sh: no results.json" >&2; exit 1; }
echo "interaction-latency-linux.sh: wrote artifacts/interaction-latency/results.json"
