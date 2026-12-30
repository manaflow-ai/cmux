#!/usr/bin/env bash
# acpmux overhead against each harness run raw, on a quiet Mac. Run alone on a worker:
#   cmux-ci run --class exclusive --script scripts/measure/acpmux-overhead.sh --ref SHA \
#     [--arg=n=20] [--arg=harness=claude,codex,opencode,gemini,pi[,antigravity]] [--arg=before=SHA] \
#     [--arg=claude=2.1.303] [--arg=codex=0.163.0] [--arg=opencode=1.19.3] --timeout 5400
# Builds acpmux at this ref (and at before=SHA, to compare a change), installs Claude Code,
# Codex, OpenCode, Gemini CLI and pi (with its ACP adapter, pi-acp) at pinned versions under the
# step (npm), uses Antigravity (agy) when the worker has it on PATH (skipped with
# ACPMUX-OVERHEAD-SKIP otherwise), and runs
# scripts/cmux-next/acpmux-overhead-bench.py: each harness raw and through acpmux, against a
# local stand-in model that answers at once (no credential, no network model), so a
# difference is acpmux's own cost. Each run is a new chat's first turn, a second prompt and a
# third that makes tool_calls= (default 5) shell calls in a row (tool_rt: their median, each
# call sent to its output back at the model; tool_nice/tool_pri: the priority the calls ran at,
# which must match the harness run directly: the never-again guard for cmux#55856).
# Exit 1 when acpmux at this ref adds more than its budget to the p50 of any metric for any
# harness: guard_ms= (default 5) plus twice the standard error of the raw median (cold starts
# vary by far more than 5 ms), plus the harness's and metric's allowance in
# scripts/measure/acpmux-overhead-budgets.json (a known gap, each with its issue, ratcheted down
# as each is fixed); guard_ms=0 measures only. The nightly gate:
# .github/workflows/acpmux-harness-parity-nightly.yml.
# Output: ACPMUX-OVERHEAD lines (the table per acpmux build); files under .build/acpmux-overhead.
# The single report returned by `cmux-ci run --artifact` is .build/acpmux-overhead/report.txt.
# It contains the machine identity and every measurement row emitted by this script.
#
# bench=daemon: the daemon's own budgets instead (plans/cmux-next/acpmux-audit.md): the release
# build of cmux-tui/crates/acpmux/tests/perf_ops.rs (every op send to reply, token to client,
# idle wakeups, processes per chat; light, STRESS and 72 chats), at this ref and, with before=SHA,
# at that ref on the same worker. No harness CLI, no npm. Output: ACPMUX-PERF lines (and
# ACPMUX-PERF-OPEN, a known over-budget finding), each with its label (before/after); per side an
# ACPMUX-PERF-STATUS line with cargo's exit and result (ok, over-budget, failed), and on a nonzero exit
# the tail of its log (ACPMUX-PERF-LOG). Each side's full cargo output: .build/acpmux-overhead/
# perf-<label>.log. Exit 1 when the build at this ref misses a budget or does not build or run; exit 3
# when the before= side did not build or run (no before rows: not a comparison). A before side that
# ran and missed a budget is a comparison (the number a fix is measured against).
#   cmux-ci run --class isolated --script scripts/measure/acpmux-overhead.sh --ref SHA \
#     --arg=bench=daemon [--arg=before=SHA] --timeout 5400 \
#     [--artifact .build/acpmux-overhead/perf-after.log] [--artifact .build/acpmux-overhead/perf-before.log]
#
# bench=prewarm: a new chat's Enter to its first answer text, cold and after the typing prewarm
# (webviews newChatPrewarm.ts, acpmux `_acpmux/prewarm`), same harnesses, stand-in model and
# acpmux build; each run in a fresh folder. Plus the idle cost of typing in 5 new chats in 5
# folders and sending none (warm sessions left, their RSS). With before=SHA both builds run.
# Output: ACPMUX-OVERHEAD lines (one table per build). Exit 1 when a prewarmed Enter at this ref
# missed the pool or a run failed.
#   cmux-ci run --class exclusive --script scripts/measure/acpmux-overhead.sh --ref SHA \
#     --arg=bench=prewarm [--arg=n=20] [--arg=before=SHA] --timeout 5400
#
# bench=hibernate: an idle chat's hibernation (acpmux hub/idle.rs): n chats per harness on screen,
# one turn each, 135 s idle, then whether their agent processes (host, harness, MCP servers) still
# run and the next prompt's time to its first answer text. With before=SHA both builds run.
#   cmux-ci run --class exclusive --script scripts/measure/acpmux-overhead.sh --ref SHA \
#     --arg=bench=hibernate --arg=harness=claude,codex [--arg=n=4] [--arg=before=SHA] --timeout 5400
#
# bench=procs: what an open chat costs in processes, each harness alone beside it through acpmux
# (Leo, 2026-11-24: "cross-comparing to claude code and codex and what processes they spawn and how
# they manage them"). n chats per harness (default 4) held open after one turn: processes, RSS and
# idle CPU per chat, the daemon's shared part, every chat's total at n, what still runs 10 s after
# each chat closes, the processes by program, and the floor (one process per chat, the harness at
# its raw size). With before=SHA both builds run. Output: ACPMUX-OVERHEAD lines (the table) and
# PROCS-ROW / PROCS-GAP JSON lines. Exit 1 when a side failed to run.
#   cmux-ci run --class exclusive --script scripts/measure/acpmux-overhead.sh --ref SHA \
#     --arg=bench=procs --arg=harness=claude,codex [--arg=n=4] [--arg=before=SHA] --timeout 5400
#
# bench=build-turn: an agent turn that runs a build (acpmux cpu_class.rs, the CPU class a session's
# harness starts at): Claude Code through acpmux, each run a fresh session whose one Bash call is a
# cold debug build of crate= (default cmux-history) in a fresh target dir. Per acpmux build: the
# turn's time, the build's own seconds and the base priority of the shell it ran in (4: background
# class). Then the same build run directly at each class (ACPMUX-BUILD-RAW lines): default,
# `taskpolicy -c utility` and `taskpolicy -b`, interleaved. With before=SHA both builds run.
# Output: ACPMUX-OVERHEAD and ACPMUX-BUILD-RAW lines. Exit 1 when a run failed.
#   cmux-ci run --class exclusive --script scripts/measure/acpmux-overhead.sh --ref SHA \
#     --arg=bench=build-turn --arg=harness=claude [--arg=n=3] [--arg=crate=cmux-history] \
#     [--arg=before=SHA] --timeout 5400
set -euo pipefail
n=""
harness="claude,codex,opencode"
before=""
claude_version="2.1.303"
codex_version="0.163.0"
opencode_version="1.19.3"
gemini_version="0.71.1"
pi_version="1.7.0"
pi_acp_version="0.0.35"
guard_ms=5
tool_calls=5
bench=harness
crate=cmux-history
# daemon_env=NAME=VALUE (repeatable): an env var for the acpmux daemon under test, e.g.
# daemon_env=ACPMUX_SPARE_HARNESS=0 to split the spare's share of a cold-start gap from the rest.
daemon_env=()
for arg in "$@"; do
  case "$arg" in
    bench=*) bench="${arg#bench=}" ;;
    n=*) n="${arg#n=}" ;;
    harness=*) harness="${arg#harness=}" ;;
    before=*) before="${arg#before=}" ;;
    claude=*) claude_version="${arg#claude=}" ;;
    codex=*) codex_version="${arg#codex=}" ;;
    opencode=*) opencode_version="${arg#opencode=}" ;;
    gemini=*) gemini_version="${arg#gemini=}" ;;
    pi=*) pi_version="${arg#pi=}" ;;
    guard_ms=*) guard_ms="${arg#guard_ms=}" ;;
    tool_calls=*) tool_calls="${arg#tool_calls=}" ;;
    crate=*) crate="${arg#crate=}" ;;
    daemon_env=*) daemon_env+=("--daemon-env" "${arg#daemon_env=}") ;;
    *) echo "acpmux-overhead.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
[[ -n "$n" ]] || { [[ "$bench" == procs ]] && n=4 || n=20; }
[[ "$n" =~ ^[1-9][0-9]{0,2}$ ]] || { echo "acpmux-overhead.sh: n is 1-999" >&2; exit 2; }
[[ "$harness" =~ ^(claude|codex|opencode|antigravity|gemini|pi)(,(claude|codex|opencode|antigravity|gemini|pi)){0,5}$ ]] || { echo "acpmux-overhead.sh: harness=claude,codex,opencode,gemini,pi,antigravity" >&2; exit 2; }
[[ -z "$before" || "$before" =~ ^[0-9a-f]{40}$ ]] || { echo "acpmux-overhead.sh: before= is a 40-character SHA" >&2; exit 2; }
for v in "$claude_version" "$codex_version" "$opencode_version" "$gemini_version" "$pi_version"; do
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "acpmux-overhead.sh: versions are X.Y.Z" >&2; exit 2; }
done
[[ "$tool_calls" =~ ^[1-9][0-9]?$ ]] || { echo "acpmux-overhead.sh: tool_calls is 1-99" >&2; exit 2; }
[[ "$guard_ms" =~ ^[0-9]{1,4}$ ]] || { echo "acpmux-overhead.sh: guard_ms is a number" >&2; exit 2; }
[[ "$bench" =~ ^(harness|daemon|prewarm|hibernate|build-turn|procs)$ ]] || { echo "acpmux-overhead.sh: bench=harness, daemon, prewarm, hibernate, build-turn or procs" >&2; exit 2; }
[[ "$crate" =~ ^[a-z0-9_-]{1,64}$ ]] || { echo "acpmux-overhead.sh: crate= is a cmux-tui package name" >&2; exit 2; }
[[ "$bench" != build-turn || "$harness" == claude ]] || { echo "acpmux-overhead.sh: bench=build-turn runs harness=claude only" >&2; exit 2; }
# Every tool this bench always calls, checked before anything runs, so a worker without one says
# which at once instead of failing after a build. npm is not one: a worker without it (cmux20-bench, ultra2) gets
# a pinned Node from measure_ensure_npm (scripts/measure/pinned-node.sh), which needs curl, shasum and tar. Build tools are checked
# where a build happens: cargo for the cmux fallback below, cargo and rustup in build-acpmux.sh when
# no acpmux is cached, so a worker with cached builds is never refused for lacking them.
need_tools() {  # need_tools WHAT TOOL...: exit 2 naming every TOOL not on PATH.
  local what="$1" tool missing=()
  shift
  for tool in "$@"; do command -v "$tool" >/dev/null 2>&1 || missing+=("$tool"); done
  (( ${#missing[@]} == 0 )) && return 0
  echo "ACPMUX-OVERHEAD-MISSING-TOOL ${missing[*]}: $what needs $* on PATH; run the step on a worker that has them" >&2
  exit 2
}
if [[ "$bench" == daemon ]]; then
  need_tools "bench=daemon" git sysctl sw_vers cargo
elif [[ "$bench" == build-turn ]]; then
  # The turn's build runs cargo and perl (its clock); ps reads its shell's priority.
  need_tools "bench=build-turn" git sysctl sw_vers curl shasum tar awk python3 ps cargo perl
elif [[ "$bench" == hibernate || "$bench" == procs ]]; then
  # Hibernation counts the agent's processes with ps (acpmux-overhead-bench.py).
  need_tools "bench=$bench" git sysctl sw_vers curl shasum tar awk python3 ps
else
  need_tools "bench=$bench" git sysctl sw_vers curl shasum tar awk python3
fi
root="$(git rev-parse --show-toplevel)"
cd "$root"
# measure_remove_scratch: a build tree here holds a read-only Go module cache, which a bare rm -rf cannot remove.
. scripts/measure/remove-scratch.sh
# Where before= is fetched from: a cmux-ci step tree has no `origin` remote, so origin's URL when
# there is one, else the repository's own URL.
fetch_url="${ACPMUX_OVERHEAD_FETCH_URL:-$(git remote get-url origin 2>/dev/null || echo https://github.com/manaflow-ai/cmux.git)}"
work="$root/.build/acpmux-overhead"
measure_remove_scratch "$work"
mkdir -p "$work/bin" "$work/tools"
# cmux-ci can return one file from the worker. Keep the machine identity and all ACPMUX rows in it,
# while preserving the live step log for the controller and GitHub summary.
report="$work/report.txt"
: > "$report"
exec > >(tee -a "$report")
if [[ "$bench" == daemon ]]; then
  echo "ACPMUX-PERF-MACHINE host=$(scutil --get ComputerName 2>/dev/null || hostname) cpu=\"$(sysctl -n machdep.cpu.brand_string)\" cores=$(sysctl -n hw.ncpu) macos=$(sw_vers -productVersion) rev=$(git rev-parse HEAD) load=\"$(sysctl -n vm.loadavg)\""
  export CI=1
  # The release daemon, as the app bundles it: the dev profile builds acpmux at opt-level 0.
  # perf LABEL TREE: cargo's whole output goes to perf-LABEL.log; the step log gets every ACPMUX-PERF*
  # row with the label, the budget assertion, one ACPMUX-PERF-STATUS line and, on a nonzero exit, the
  # log's tail. Returns 0 (ok), 1 (ran and missed a budget: the bench's assertion) or 2 (did not build or run).
  perf() {
    local label="$1" tree="$2" log="$work/perf-$1.log" code=0 result=ok
    (cd "$tree/cmux-tui" && CARGO_TARGET_DIR="$work/target-$label" cargo test --release --locked \
      -p acpmux --test perf_ops -- --nocapture 2>&1) | tee "$log" \
      | sed -n "s/^\(ACPMUX-PERF[A-Z-]*\) /\1 $label /p;/^over the daemon budgets: \[/,/^]/p" || code=$?
    if (( code != 0 )); then
      # perf_ops asserts its budgets last: the panic payload `over the daemon budgets: [...]` starts a line
      # (after `panicked at ...:`) and libtest ends with `test result: FAILED`. Any other failure means the side
      # has no complete rows (no test target, a lock or compile error, a daemon that did not start). A rustc
      # error that quotes the assert line (`634 |     assert!(..., "over the daemon budgets: ...`) is one.
      if grep -q '^over the daemon budgets: \[' "$log" && grep -q '^test result: FAILED' "$log"; then
        result=over-budget
      else
        result=failed
      fi
    fi
    echo "ACPMUX-PERF-STATUS $label exit=$code result=$result log=$log"
    (( code == 0 )) || tail -n 40 "$log" | sed "s/^/ACPMUX-PERF-LOG $label /"
    case "$result" in ok) return 0 ;; over-budget) return 1 ;; *) return 2 ;; esac
  }
  before_rc=0
  if [[ -n "$before" ]]; then
    depth=()
    [[ "$(git rev-parse --is-shallow-repository)" == true ]] && depth=(--depth 1)
    git fetch --no-recurse-submodules -q ${depth[@]+"${depth[@]}"} "$fetch_url" "$before"
    git worktree add -q --detach "$work/before-src" "$before"
    trap 'git -C "$root" worktree remove --force "$work/before-src" 2>/dev/null || true' EXIT
    perf before "$work/before-src" || before_rc=$?
  fi
  status=0
  perf after "$root" || status=1
  echo "ACPMUX-PERF-LOAD end $(sysctl -n vm.loadavg)"
  if (( status == 0 && before_rc == 2 )); then
    echo "ACPMUX-PERF-INCOMPLETE before=$before did not build or run (ACPMUX-PERF-LOG before): no comparison" >&2
    status=3
  fi
  exit "$status"
fi
echo "ACPMUX-OVERHEAD-MACHINE host=$(scutil --get ComputerName 2>/dev/null || hostname) cpu=\"$(sysctl -n machdep.cpu.brand_string)\" cores=$(sysctl -n hw.ncpu) macos=$(sw_vers -productVersion) rev=$(git rev-parse HEAD) load=\"$(sysctl -n vm.loadavg)\""

# The build scripts run Cargo only on a build host; this step is one.
export CI=1
# Lazy ghostty-next submodule init: only needed when falling back to a local Cargo build.
ensure_ghostty_submodule() {
  local dir="$1"
  [[ -f "$dir/ghostty-next/build.zig" ]] && return 0
  (cd "$dir" && git submodule update --init --depth 1 ghostty-next)
}
# Published-first acpmux resolution: check commit-addressed cache and the attested same-tree
# published companion (pin-cmux-tui.sh fetch-acpmux) before compiling Release acpmux with Cargo
# (saves ~20-45 min and ~28 GB peak RAM on exclusive Macs). Set CMUX_ACPMUX_FORCE_BUILD=1 to compile.
fetch_or_build_acpmux() {
  local dir="$1" out_bin="$2" cached_bin=""
  if [[ "${CMUX_ACPMUX_FORCE_BUILD:-0}" != 1 ]]; then
    if [[ -x "$dir/scripts/cmux-next/build-acpmux.sh" ]]       && cached_bin="$(cd "$dir" && "$dir/scripts/cmux-next/build-acpmux.sh" --cached-only --print-path 2>/dev/null)"       && [[ -x "$cached_bin" ]]; then
      echo "ACPMUX-OVERHEAD acpmux: cached $cached_bin"
      cp "$cached_bin" "$out_bin"
      chmod 755 "$out_bin"
      return 0
    fi
    if [[ -x "$dir/scripts/cmux-next/pin-cmux-tui.sh" ]]; then
      if (cd "$dir" && CMUX_TUI_TREE_WAIT_SECONDS="${CMUX_TUI_TREE_WAIT_SECONDS:-0}"           "$dir/scripts/cmux-next/pin-cmux-tui.sh" fetch-acpmux) >&2         && cached_bin="$(cd "$dir" && "$dir/scripts/cmux-next/pin-cmux-tui.sh" acpmux-path 2>/dev/null)"         && [[ -x "$cached_bin" ]]; then
        echo "ACPMUX-OVERHEAD acpmux: published attested companion $cached_bin"
        cp "$cached_bin" "$out_bin"
        chmod 755 "$out_bin"
        return 0
      fi
    fi
  fi
  ensure_ghostty_submodule "$dir"
  (cd "$dir" && scripts/cmux-next/build-acpmux.sh --output "$out_bin")
}
# acpmux gives every chat cmux's own tools (`cmux mcp serve`, found next to its executable), so
# each acpmux build gets the cmux binary of this ref beside it: the published cmux-tui tree,
# else built here.
key="$(python3 scripts/ci/cmux_tui_tree_key.py HEAD)"
tree="${CMUX_TUI_PIN_BASE:-https://files.cmux.com/cmux-tui}/tree/$key"
mkdir -p "$work/after" "$work/before"
if curl -fsSL --proto '=https' "$tree/cmux-tui-aarch64-apple-darwin" -o "$work/cmux"; then
  sum="$(curl -fsSL --proto '=https' "$tree/cmux-tui-aarch64-apple-darwin.sha256" | awk '{print $1}')"
  [[ "$(shasum -a 256 "$work/cmux" | awk '{print $1}')" == "$sum" ]] || { echo "ACPMUX-OVERHEAD cmux sha256 mismatch ($key)" >&2; exit 1; }
else
  need_tools "the cmux build (no published cmux-tui tree for $key)" cargo
  ensure_ghostty_submodule "$root"
  # One target dir and one triple for this build and acpmux's: two cold release builds in two dirs
  # (50 + 30 min on a loaded worker) ran the parity nightly past its 90 min step (run 48285313168,
  # exit 124) before a harness ran. A managed worker's warm fleet dir when it has one; build-acpmux.sh
  # then builds in that same dir (its own slot pick could land in another).
  shared_target="$work/target"
  if [[ "${CMUX_FLEET_WORKER_TRUSTED:-0}" == 1 && -r scripts/ci/fleet-rust-cache.sh ]]; then
    # shellcheck disable=SC1091
    . scripts/ci/fleet-rust-cache.sh
    shared_target="$(fleet_rust_target_dir acpmux aarch64-apple-darwin "$root/cmux-tui")" || shared_target="$work/target"
  fi
  mkdir -p "$shared_target"
  (cd cmux-tui && CARGO_TARGET_DIR="$shared_target" cargo build --release --locked -p cmux-tui --target aarch64-apple-darwin)
  cp "$shared_target/aarch64-apple-darwin/release/cmux-tui" "$work/cmux"
  export CMUX_NEXT_ACPMUX_TARGET_DIR="$shared_target"
  export CMUX_FLEET_WORKER_TRUSTED=0
fi
chmod 755 "$work/cmux"
cp "$work/cmux" "$work/after/cmux"
cp "$work/cmux" "$work/before/cmux"
fetch_or_build_acpmux "$root" "$work/after/acpmux"
if [[ -n "$before" ]]; then
  # --depth only in an already-shallow checkout; it would make a full clone shallow.
  depth=()
  [[ "$(git rev-parse --is-shallow-repository)" == true ]] && depth=(--depth 1)
  git fetch --no-recurse-submodules -q ${depth[@]+"${depth[@]}"} "$fetch_url" "$before"
  git worktree add -q --detach "$work/before-src" "$before"
  trap 'git -C "$root" worktree remove --force "$work/before-src" 2>/dev/null || true' EXIT
  fetch_or_build_acpmux "$work/before-src" "$work/before/acpmux"
fi

# Install only the npm harness CLIs requested by harness= (plus claude for build-turn), cached by
# pinned Node + package versions so repeat runs skip npm install completely.
. "$root/scripts/measure/pinned-node.sh"
measure_ensure_npm "$work/node" ACPMUX-OVERHEAD
req_harnesses=",$harness,"
[[ "$bench" == build-turn ]] && req_harnesses="${req_harnesses}claude,"
npm_pkgs=()
[[ "$req_harnesses" == *,claude,* ]] && npm_pkgs+=("@anthropic-ai/claude-code@$claude_version")
[[ "$req_harnesses" == *,codex,* ]] && npm_pkgs+=("@openai/codex@$codex_version")
[[ "$req_harnesses" == *,opencode,* ]] && npm_pkgs+=("opencode-ai@$opencode_version")
[[ "$req_harnesses" == *,gemini,* ]] && npm_pkgs+=("@google/gemini-cli@$gemini_version")
[[ "$req_harnesses" == *,pi,* ]] && npm_pkgs+=("@earendil-works/pi-coding-agent@$pi_version" "pi-acp@$pi_acp_version")
tools_prefix="$work/tools"
if (( ${#npm_pkgs[@]} > 0 )); then
  node_ver="$(node --version 2>/dev/null || echo unknown)"
  tools_key="$(printf '%s\n' "$node_ver" ${npm_pkgs[@]+"${npm_pkgs[@]}"} | shasum -a 256 | awk '{print substr($1,1,24)}')"
  tools_cache_root="${CMUX_ACPMUX_TOOLS_CACHE:-$HOME/Library/Caches/cmux-acpmux-overhead-tools}"
  cached_tools="$tools_cache_root/$tools_key"
  if [[ -f "$cached_tools/.ready" && -d "$cached_tools/node_modules/.bin" ]]; then
    tools_prefix="$cached_tools"
    echo "ACPMUX-OVERHEAD tools: cache hit ($tools_key)"
  elif mkdir -p "$tools_cache_root" 2>/dev/null && tmp_tools="$(mktemp -d "$tools_cache_root/.tmp.$tools_key.XXXXXX" 2>/dev/null)"; then
    if npm install --prefix "$tmp_tools" --no-fund --no-audit ${npm_pkgs[@]+"${npm_pkgs[@]}"} >/dev/null       && : > "$tmp_tools/.ready"; then
      if mv "$tmp_tools" "$cached_tools" 2>/dev/null; then
        tools_prefix="$cached_tools"
        echo "ACPMUX-OVERHEAD tools: cached ($tools_key)"
      else
        rm -rf "$tmp_tools"
        if [[ -f "$cached_tools/.ready" ]]; then
          tools_prefix="$cached_tools"
        else
          npm install --prefix "$work/tools" --no-fund --no-audit ${npm_pkgs[@]+"${npm_pkgs[@]}"} >/dev/null
        fi
      fi
    else
      rm -rf "$tmp_tools"
      exit 1
    fi
  else
    npm install --prefix "$work/tools" --no-fund --no-audit ${npm_pkgs[@]+"${npm_pkgs[@]}"} >/dev/null
  fi
  export PATH="$tools_prefix/node_modules/.bin:$PATH"
fi
# Antigravity (agy) has no npm package: it runs when the worker has agy on PATH (or
# ACPMUX_BENCH_AGY names it), and otherwise is skipped with ACPMUX-OVERHEAD-SKIP, not failed.
agy_bin="${ACPMUX_BENCH_AGY:-agy}"
agy_version=""
if [[ ",$harness," == *,antigravity,* ]]; then
  if command -v "$agy_bin" >/dev/null 2>&1; then
    # acpmux finds agy on PATH, so a named binary's directory goes first.
    [[ "$agy_bin" == */* ]] && export PATH="$(cd "$(dirname "$agy_bin")" && pwd):$PATH"
    agy_version=" antigravity $("$agy_bin" --version 2>/dev/null | head -n1)"
  else
    echo "ACPMUX-OVERHEAD-SKIP antigravity: $agy_bin is not on PATH; install the Antigravity CLI (agy) on this worker to measure it" >&2
    harness="$(tr ',' '\n' < <(printf '%s\n' "$harness") | { grep -vx antigravity || true; } | paste -sd, -)"
    [[ -n "$harness" ]] || { echo "ACPMUX-OVERHEAD-MISSING-TOOL agy: harness=antigravity needs agy on PATH; run the step on a worker that has it" >&2; exit 2; }
  fi
fi
bin_versions=""
for _h in claude codex opencode gemini pi; do
  if [[ "$req_harnesses" == *,"$_h",* ]] && command -v "$_h" >/dev/null 2>&1; then
    bin_versions+=" $_h $($_h --version)"
  fi
done
echo "ACPMUX-OVERHEAD-BIN${bin_versions}$agy_version"

status=0
mode=overhead
[[ "$bench" == prewarm ]] && mode=prewarm
if [[ "$bench" == build-turn ]]; then
  # The bench gives the harness a scratch HOME: the build names the step's own toolchain.
  cargo_home="${CARGO_HOME:-$HOME/.cargo}" rustup_home="${RUSTUP_HOME:-$HOME/.rustup}"
  (cd cmux-tui && CARGO_HOME="$cargo_home" RUSTUP_HOME="$rustup_home" cargo fetch --locked >/dev/null)
  mkdir -p "$work/build-targets"
  # The turn's Bash call runs this script: its shell's priority, then the build's seconds and exit.
  cat > "$work/build-turn.sh" <<SH
echo "BUILD-PRI \$(ps -o pri= -p \$\$)"
cd "$root/cmux-tui" || exit 1
t="\$(mktemp -d "$work/build-targets/t.XXXXXX")"
s="\$(perl -MTime::HiRes=time -e 'printf "%.2f", time')"
CARGO_HOME="$cargo_home" RUSTUP_HOME="$rustup_home" PATH="$(dirname "$(command -v cargo)"):\$PATH" \\
  CARGO_TARGET_DIR="\$t" cargo build --offline --locked -q -p "$crate" >/dev/null 2>&1
e=\$?
echo "BUILD-SECONDS \$(perl -MTime::HiRes=time -e 'printf "%.2f", time - \$ARGV[0]' "\$s")"
echo "BUILD-EXIT \$e"
rm -rf "\$t"
exit "\$e"
SH
  build_cmd="/bin/sh $(printf '%q' "$work/build-turn.sh")"
  turn() {
    local label="$1" bin="$2"
    python3 -I scripts/cmux-next/acpmux-overhead-bench.py --acpmux "$bin" --mode build-turn --build-cmd "$build_cmd" \
      -n "$n" --warmup 1 --label "$label" --json "$work/$label.json" --md "$work/table.md" 2> "$work/$label.log" | sed "s/^/ACPMUX-OVERHEAD /"
    tail -n 8 "$work/$label.log" | sed "s/^/ACPMUX-OVERHEAD-LOG $label /"
    python3 -I -c 'import json,sys; sys.exit(1 if json.load(open(sys.argv[1]))["claude"]["errors"] else 0)' "$work/$label.json"
  }
  [[ -n "$before" ]] && { turn before "$work/before/acpmux" || status=1; }
  turn after "$work/after/acpmux" || status=1
  # The same build, run directly at each class, interleaved.
  for k in $(seq 1 "$n"); do
    for cls in default utility background; do
      case "$cls" in
        default) wrap=() ;;
        utility) wrap=(/usr/sbin/taskpolicy -c utility) ;;
        background) wrap=(/usr/sbin/taskpolicy -b) ;;
      esac
      rc=0
      out="$(${wrap[@]+"${wrap[@]}"} /bin/sh -c "$build_cmd")" || rc=$?
      echo "ACPMUX-BUILD-RAW $cls run=$k $(echo "$out" | tr '\n' ' ')"
      (( rc == 0 )) || { echo "ACPMUX-BUILD-RAW-FAIL $cls run=$k exit=$rc"; status=1; }
    done
  done
  echo "ACPMUX-OVERHEAD-LOAD end $(sysctl -n vm.loadavg)"
  exit "$status"
fi
[[ "$bench" == hibernate ]] && mode=hibernate
[[ "$bench" == procs ]] && mode=procs
# CMUX_ACPMUX_TRACE_BENCH=1 (a ci-step bench toggle: the controller passes CMUX_<NAME>_BENCH): the stand-in model
# writes every request it gets, with its time and body, to $work/requests-<label>.jsonl, so a hop of a turn (a
# tool's round trip, a side request acpmux adds) can be read per request. Bring it back with
# --artifact .build/acpmux-overhead/requests-after.jsonl.
run() {
  local label="$1" bin="$2" trace=()
  [[ "${CMUX_ACPMUX_TRACE_BENCH:-0}" == 1 ]] && trace=(env "ACPMUX_BENCH_LOG=$work/requests-$label.jsonl")
  ${trace[@]+"${trace[@]}"} python3 -I scripts/cmux-next/acpmux-overhead-bench.py --acpmux "$bin" --harness "$harness" -n "$n" --mode "$mode" --tool-calls "$tool_calls" \
    ${daemon_env[@]+"${daemon_env[@]}"} --label "$label" --json "$work/$label.json" --md "$work/table.md" 2> "$work/$label.log" | sed "s/^/ACPMUX-OVERHEAD /"
}
if [[ "$bench" == hibernate ]]; then
  [[ -n "$before" ]] && run before "$work/before/acpmux"
  run after "$work/after/acpmux"
  tail -n 20 "$work/after.log" | sed "s/^/ACPMUX-OVERHEAD-LOG /"
  exit 0
fi
if [[ "$bench" == procs ]]; then
  [[ -n "$before" ]] && { run before "$work/before/acpmux" || status=1; }
  run after "$work/after/acpmux" || status=1
  tail -n 20 "$work/after.log" | sed "s/^/ACPMUX-OVERHEAD-LOG /"
  echo "ACPMUX-OVERHEAD-LOAD end $(sysctl -n vm.loadavg)"
  exit "$status"
fi
if [[ "$bench" == prewarm ]]; then
  [[ -n "$before" ]] && run before "$work/before/acpmux"
  run after "$work/after/acpmux"
  tail -n 20 "$work/after.log" | sed "s/^/ACPMUX-OVERHEAD-LOG /"
  echo "ACPMUX-OVERHEAD-LOAD end $(sysctl -n vm.loadavg)"
  python3 -I - "$work/after.json" <<'PY' || status=1
import json, sys
d = json.load(open(sys.argv[1]))
bad = []
for h, s in d.items():
    if h.startswith("_"):
        continue
    if s["errors"]:
        bad.append(f"{h}: {len(s['errors'])} failed runs, first: {s['errors'][0]}")
    hits = [r.get("pool_hit", 0) for r in s["runs"]["prewarmed"]]
    print(f"ACPMUX-PREWARM-HITS {h} {sum(hits)}/{len(hits)}")
    if not hits or sum(hits) < len(hits):
        bad.append(f"{h}: a prewarmed Enter missed the pool ({sum(hits)}/{len(hits)})")
for b in bad:
    print("ACPMUX-PREWARM-FAIL " + b)
sys.exit(1 if bad else 0)
PY
  exit "$status"
fi
[[ -n "$before" ]] && run before "$work/before/acpmux"
# The daemon's log of the after side: its pool and spare lines say why a session/new started cold
# (the parity red's cold-start gap, ACPMUX-START-POOL).
BENCH_KEEP_LOG="$work/daemon-after.log" run after "$work/after/acpmux"
if [[ -f "$work/daemon-after.log" ]]; then
  grep -i -E 'spare|pool|claim|warming' "$work/daemon-after.log" | tail -n 80 | cut -c1-400 | sed 's/^/ACPMUX-OVERHEAD-POOLLOG /' || true
fi
[[ -n "$before" ]] && run before-again "$work/before/acpmux"
echo "ACPMUX-OVERHEAD-LOAD end $(sysctl -n vm.loadavg)"
# A noisy host (hq docs/handbook/background-indexer-skews-a-measurement.md): the worker marks a step it
# started on a loaded Mac with CMUX_CI_HOST_NOISY=1, and load can also arrive during the runs (12-03 run
# 47209200441: cmux9 load1 23 at start, 104 at the end on 14 cores, and acpmux came out 299 ms *faster* than
# raw claude at ready, 1080 ms faster than raw gemini). A millisecond delta from such a host is noise, so it is
# printed as ACPMUX-OVERHEAD-NOISY and not judged; counts, bytes, priority and failed runs still gate.
noisy="${CMUX_CI_HOST_NOISY:-0}"
load_bound="${CMUX_CI_MEASURE_NOISE_LOAD:-0.5}"
end_load1="$(sysctl -n vm.loadavg | awk '{print $2}')"
if awk -v l="$end_load1" -v c="$(sysctl -n hw.ncpu)" -v b="$load_bound" 'BEGIN{exit !(l > c * b)}'; then
  noisy=1
fi
[[ "$noisy" == 1 ]] && echo "ACPMUX-OVERHEAD-NOISY host: start ${CMUX_CI_HOST_NOISE:-${CMUX_CI_HOST_NOISY:-0}}, load1 $end_load1 at the end on $(sysctl -n hw.ncpu) cores (bound $load_bound a core): millisecond deltas are not judged"
python3 -I - "$work/after.json" "$guard_ms" scripts/measure/acpmux-overhead-budgets.json "$noisy" <<'PY' || status=1
import json, statistics, sys
d, guard = json.load(open(sys.argv[1])), float(sys.argv[2])
noisy = len(sys.argv) > 4 and sys.argv[4] == "1"
# A known gap's allowance per harness and metric, over guard and noise (each names its issue).
budgets = json.load(open(sys.argv[3])).get("budgets", {})
bad = []
for h, s in d.items():
    if h.startswith("_"):
        continue
    if s["errors"]:
        bad.append(f"{h}: {len(s['errors'])} failed runs, first: {s['errors'][0]}")
    # request_kb_each, not request_kb: the run's total scales with its request count (tool_calls),
    # so the gate reads what acpmux adds to each model request (cmux#65869).
    for m in ("ready", "first", "end", "warm_first", "warm_end", "tool_rt", "tool_end", "requests", "request_kb_each"):
        delta = s["delta_p50"][m]
        raw = sorted(r[m] for r in s["runs"]["raw"] if r.get(m) is not None)
        # Noise: the standard error of the raw median (1.25 IQR / sqrt n), so a cold start
        # that varies by hundreds of ms is judged against its own spread, never under guard.
        iqr = raw[(3 * len(raw)) // 4] - raw[len(raw) // 4] if len(raw) >= 4 else 0.0
        allowance = float((budgets.get(h) or {}).get(m, {}).get("ms", 0))
        limit = guard + 2 * 1.25 * iqr / max(1, len(raw)) ** 0.5 + allowance
        # Each metric in its own unit: a request count or KB read as ms misleads whoever fixes it.
        unit = {"requests": "requests", "request_kb_each": "KB a request"}.get(m, "ms")
        print(f"ACPMUX-OVERHEAD-DELTA {h} {m} {delta} {unit} (limit {limit:.1f} {unit})")
        if guard and (delta is None or delta > limit):
            if noisy and unit == "ms" and delta is not None:
                print(f"ACPMUX-OVERHEAD-NOISY {h} {m}: acpmux adds {delta} ms at p50 (limit {limit:.1f} ms), not judged on a noisy host")
            else:
                bad.append(f"{h} {m}: acpmux adds {delta} {unit} at p50 (limit {limit:.1f} {unit})")
    # Priority (cmux#55856, Lawrence 2026-11-26: "remember the nice issue or process priority in
    # acpmux? how to make sure it never happens again?"): every tool call an agent makes through
    # acpmux runs at the priority it gets run directly, at any guard. The highest nice and the
    # lowest scheduler priority any acpmux call ran at, against the same of the raw runs; macOS's
    # background class shows as pri 4 against 31, a renice as nice above 0. And every run made all
    # of its tool turn's calls.
    def worst(side, m, f):
        xs = [r[m] for r in s["runs"][side] if r.get(m) is not None]
        return f(xs) if xs else None
    rn, an = worst("raw", "tool_nice", max), worst("acpmux", "tool_nice", max)
    rp, ap = worst("raw", "tool_pri", min), worst("acpmux", "tool_pri", min)
    print(f"ACPMUX-OVERHEAD-PRIO {h} nice raw {rn} acpmux {an}; pri raw {rp} acpmux {ap}")
    if an is None or (rn is not None and an > rn) or (rn is None and an > 0):
        bad.append(f"{h}: an acpmux tool call ran at nice {an} (raw {rn})")
    if ap is not None and rp is not None and ap < rp - 5:
        bad.append(f"{h}: an acpmux tool call ran at scheduler priority {ap} (raw {rp}): a background class")
    short = [r.get("tool_calls") for r in s["runs"]["acpmux"] if r.get("tool_calls") != max(
        [x.get("tool_calls") or 0 for x in s["runs"]["raw"]] or [0])]
    if short:
        bad.append(f"{h}: {len(short)} acpmux runs made fewer tool calls than raw ({short[:3]})")
for b in bad:
    print("ACPMUX-OVERHEAD-FAIL " + b)
sys.exit(1 if bad else 0)
PY
exit "$status"
