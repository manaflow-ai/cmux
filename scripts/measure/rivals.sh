#!/usr/bin/env bash
# rivals (Leo, 2026-11-22, ask-7c96907088: "compare to claude and codex and t3 code too. we absolutely need as many
# numbers as possible [...] go look at edge/chrome/safari/slack/helium too"): cmux NEXT (latest NIGHTLY by default,
# build=VERSION to match a fresh launch) against Zed, Claude, ChatGPT (apps=chatgpt), Codex, T3 Code,
# Slack, Chrome, Edge, Helium, Safari and Rex (when the host has
# /Applications/Rex.app): first launch of a new install, launch after purge (close to a restart), warm relaunch,
# the CPU and peak RAM each costs, and a 5 minute idle soak (RAM ceiling, growth per minute, CPU, wakeups); per app
# the bundle size and its count of signed code items. quarantined=1 adds the first launch of a copy carrying a
# browser download's quarantine (RFD 0131 G): run it only on a Mac that approves the first-open prompt, or the
# row is null and the prompt stays up.
# Method: scripts/perf-bench/rivals.py. Run alone on an idle Mac with a console user (it launches apps):
#   cmux-ci run --class exclusive --measurement --label bench --script scripts/measure/rivals.sh --ref SHA \
#     --artifact artifacts/rivals/results.json [--arg=apps=cmux,claude,...] [--arg=build=VERSION] [--arg=rounds=1] [--arg=warm=3]
#     [--arg=after=20] [--arg=soak=300] [--arg=sample=10] [--arg=maxload=4] [--arg=quarantined=1]
#     [--arg=settlecut=90] [--arg=troughevery=S] [--arg=tabs=N] [--arg=signedin=NAME=DIR ...]
# RFD 0062 (hq docs/rfd/0062-ram-cpu-ceiling-and-growth.md): soak=28800 is the 8 h long-growth soak (troughs read
# every soak/12 s, forced by a memory-pressure notice when sudo allows); tabs=N adds a background-tabs soak for the
# browsers; signedin=NAME=DIR a soak from a signed-in profile folder on the bench Mac.
# Output: RIVALS.md in the log, artifacts/rivals/{results.json,RIVALS.md,samples.jsonl}.
set -euo pipefail
apps="cmux,rex,zed,claude,codex,t3code,slack,chrome,edge,helium,safari" rounds=1 warm=3 after=20 soak=300 sample=10 maxload=4
settlecut=90 tabs=0 quarantined=0
extra=()
want=()
need_nightly=0
for arg in "$@"; do
  case "$arg" in
    build=*) need_nightly=1; want+=("--nightly-build=${arg#build=}") ;;
    apps=*) apps="${arg#apps=}" ;;
    rounds=*) rounds="${arg#rounds=}" ;;
    warm=*) warm="${arg#warm=}" ;;
    after=*) after="${arg#after=}" ;;
    soak=*) soak="${arg#soak=}" ;;
    sample=*) sample="${arg#sample=}" ;;
    maxload=*) maxload="${arg#maxload=}" ;;
    quarantined=*) quarantined="${arg#quarantined=}" ;;
    settlecut=*) settlecut="${arg#settlecut=}" ;;
    troughevery=*) extra+=(--trough-every "${arg#troughevery=}") ;;
    tabs=*) tabs="${arg#tabs=}" ;;
    signedin=*) extra+=(--signed-in "${arg#signedin=}") ;;
    *) echo "rivals.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
cd "$(git rev-parse --show-toplevel)"
sha="$(git rev-parse HEAD)"
out="artifacts/rivals"
work=".build/rivals"
chmod -R u+w "$out" "$work" 2>/dev/null || true
rm -rf "$out" "$work"
mkdir -p "$out" "$work"
echo "RIVALS-MACHINE host=$(scutil --get ComputerName 2>/dev/null || hostname) sha=$sha chip=\"$(sysctl -n machdep.cpu.brand_string)\" macos=$(sw_vers -productVersion) load=\"$(uptime | sed 's/.*load averages*: //')\""
IFS=, read -ra names < <(printf '%s\n' "$apps")
for name in "${names[@]}"; do
  case "$name" in
    cmux) want+=(cmux-nightly) ;;
    safari | rex | claude-code) ;;
    *) want+=("$name") ;;
  esac
done
bundles=()
while IFS= read -r line; do
  case "$line" in
    cmux-nightly=*) need_nightly=0; bundles+=(--app "cmux=${line#cmux-nightly=}") ;;
    *=*) bundles+=(--app "$line") ;;
  esac
done < <(python3 scripts/perf-bench/fetch_browsers.py ${want[@]+"${want[@]}"})
if (( need_nightly )); then
  echo "rivals.sh: requested NIGHTLY build unavailable" >&2
  exit 1
fi
# claude-code: the Claude Code CLI, a terminal program (rivals.py CLI). Its own installer, into a home kept outside the
# per-run $work (so later runs reuse it and only update), latest release like fetch_browsers' apps; else the host's.
case ",$apps," in
  *,claude-code,*)
    cchome="$PWD/.build/rivals-cli/home"
    mkdir -p "$cchome"
    cc="$cchome/.local/bin/claude"
    if ! curl -fsSL --max-time 120 https://claude.ai/install.sh | HOME="$cchome" bash >"$out/claude-code-install.log" 2>&1; then
      echo "rivals.sh: Claude Code install failed (see $out/claude-code-install.log)" >&2
    fi
    [ -x "$cc" ] || cc="$(command -v claude || true)"
    if [ -n "$cc" ]; then
      echo "RIVALS-CLI claude-code=$cc version=\"$("$cc" --version 2>/dev/null | head -1)\""
      bundles+=(--app "claude-code=$cc")
    fi
    ;;
esac
[ "$quarantined" = 1 ] && extra+=(--quarantined)
status=0
python3 scripts/perf-bench/rivals.py run --out "$work/run" --work "$work/profiles" ${bundles[@]+"${bundles[@]}"} \
  --apps "$apps" --rounds "$rounds" --warm "$warm" --after "$after" --soak "$soak" --sample "$sample" \
  --max-load "$maxload" --settle-cut "$settlecut" --tabs "$tabs" ${extra[@]+"${extra[@]}"} --cmux-ref "$sha" || status=$?
[ -f "$work/run/meta.json" ] || exit "${status:-1}"
cp "$work/run/samples.jsonl" "$out/" 2>/dev/null || true
python3 scripts/perf-bench/rivals.py report --out "$work/run" --md "$out/RIVALS.md" --json "$out/results.json" || status=$?
chmod -R u+w "$work" 2>/dev/null || true
exit "$status"
