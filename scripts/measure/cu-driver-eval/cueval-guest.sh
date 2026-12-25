#!/usr/bin/env bash
# Runs the CU hill-climb suite (evals/computer-use, prereg-cu-hill-climb-macos.json: 20 macOS tasks x
# 3 trials, arm cmux-cu, claude opus) inside a cu-driver-bench VM (cu-driver-bench.sh suite=cueval),
# in the console user's login session (guest-start.sh starts it as a LaunchAgent). The route stage has
# already put the pinned Claude Code at /opt/homebrew/bin/claude, its managed settings on the route.
#   cueval-guest.sh [trials=N] [tasks=a,b] [cu_cli=SHA] [agent=0|1] [ARG...]   (reps=, drivers=, electron= are ignored)
# Before the agent tier it runs cueval's no-model tiers against the same Nightly: `cueval tools` (every tool
# case, agent_cursor_visible among them) and `cueval multi-agent` (leases off and on, parallel-no-thrash),
# into cueval/tool-tier.jsonl and multi-agent.jsonl. agent=0 (the bench's route did not answer) runs only those.
# cu_cli=SHA: the agent's Computer Use MCP server is ~/cu-eval/engines/cu-cli/acpmux computer-use-mcp
# (built at SHA on the worker, cu-driver-bench.sh cu_cli=) against the Nightly's daemon and worker.
# It installs the newest cmux NEXT Nightly from its feed, grants it, bash and the pinned Python TCC
# (the VM has SIP off), opens it, waits for its daemon socket, then runs cueval. trials= or tasks=
# other than the prereg's run unregistered (--split all needs a prereg, so they use --split dev).
# Writes ~/cu-eval/artifacts/cu-driver-eval/cueval/{results,calls}.jsonl and cu-driver-eval.tgz.
set -uo pipefail
trials=3 tasks="" cu_cli="" agent=1
for arg in "$@"; do
  case "$arg" in
    trials=*) trials="${arg#trials=}" ;;
    tasks=*) tasks="${arg#tasks=}" ;;
    cu_cli=*) cu_cli="${arg#cu_cli=}" ;;
    agent=*) agent="${arg#agent=}" ;;
  esac
done
[[ "$trials" =~ ^[0-9]{1,2}$ && "$tasks" =~ ^[a-z0-9,-]*$ ]] || { echo "cueval-guest.sh: trials= is a number, tasks= a comma list" >&2; exit 2; }
[[ -z "$cu_cli" || "$cu_cli" =~ ^[0-9a-f]{40}$ ]] || { echo "cueval-guest.sh: cu_cli= is a full sha" >&2; exit 2; }
[[ "$agent" == 0 || "$agent" == 1 ]] || { echo "cueval-guest.sh: agent= is 0 or 1" >&2; exit 2; }
root="${CU_DRIVER_EVAL_ROOT:-$HOME/cu-eval}"
here="$root/scripts/measure/cu-driver-eval"
out="$root/artifacts/cu-driver-eval"
work="$root/.build/cueval"
cache="$HOME/Library/Caches/cmux/cu-driver-eval"
rm -rf "$out" "$work" "$root/artifacts/cu-driver-eval.tgz"
mkdir -p "$out/cueval" "$work" "$cache"
facts="$out/cueval/run.json"
note() { echo "CU-DRIVER-EVAL-STAGE $*"; }
finish() {
  [[ -n "${1:-}" ]] && { echo "CU-DRIVER-EVAL-ERROR $1"; printf '%s\n' "$1" >"$out/cueval/blocked.txt"; }
  tar -czf "$root/artifacts/cu-driver-eval.tgz" -C "$root/artifacts" cu-driver-eval
}
pin() { python3 -I -c 'import functools, json, sys; print(functools.reduce(lambda d, k: d[k], sys.argv[2:], json.load(open(sys.argv[1]))))' "$here/pins.json" "$@"; }

note "python"
# cueval needs Python 3.10 or later; the image has only the Command Line Tools' 3.9.
# The Python pin is bench_v2's (pins.json has no top-level "python"); an empty
# sum would match a missing file's empty shasum and fail later as "unpack".
py_sum=$(pin bench_v2 python sha256) py_url=$(pin bench_v2 python url)
[[ "$py_sum" =~ ^[0-9a-f]{64}$ && -n "$py_url" ]] || { finish "pins.json has no bench_v2.python sha256 and url"; exit 4; }
py_tgz="$cache/python-$py_sum.tar.gz"
if [[ "$(shasum -a 256 "$py_tgz" 2>/dev/null | awk '{print $1}')" != "$py_sum" ]]; then
  curl -fsSL --retry 3 --retry-all-errors -o "$py_tgz.part" "$py_url" && mv "$py_tgz.part" "$py_tgz"
fi
[[ "$(shasum -a 256 "$py_tgz" 2>/dev/null | awk '{print $1}')" == "$py_sum" ]] || { rm -f "$py_tgz"; finish "could not fetch the pinned Python"; exit 4; }
tar -xzf "$py_tgz" -C "$work" || { finish "could not unpack the pinned Python"; exit 4; }
py="$work/python/bin/python3"
"$py" -V || { finish "the pinned Python does not run"; exit 4; }

note "nightly"
# The newest build on the NEXT feed with a DMG, as the probes install it (cmuxterm-hq cloud_chat_app_probe.py).
feed=https://files-next.cmux.com/nightly-next/appcast-arm64.xml
curl -fsSL --retry 3 --retry-all-errors -m 60 -o "$work/appcast.xml" "$feed" || { finish "could not read the NEXT feed"; exit 4; }
read -r build commit dmg_url < <("$py" -I - "$work/appcast.xml" <<'EOF'
import re, sys
text = open(sys.argv[1]).read()
best = None
for item in re.findall(r"<item>(.*?)</item>", text, re.S):
    version = re.search(r"<sparkle:version>([0-9]+)</sparkle:version>", item)
    commit = re.search(r"sourceCommit[^>]*>([0-9a-f]{40})<", item)
    url = re.search(r'<enclosure url="(https://files-next\.cmux\.com/[^"]+\.dmg)"', item)
    if version and url and (best is None or int(version.group(1)) > int(best[0])):
        best = (version.group(1), commit.group(1) if commit else "-", url.group(1))
print(*(best or ("", "", "")))
EOF
)
[[ -n "${dmg_url:-}" ]] || { finish "the NEXT feed names no build with a DMG"; exit 4; }
echo "nightly build $build commit $commit"
curl -fsSL --retry 3 --retry-all-errors -o "$work/nightly.dmg" "$dmg_url" || { finish "could not download $dmg_url"; exit 4; }
mkdir -p "$work/mnt"
hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$work/mnt" "$work/nightly.dmg" >/dev/null || { finish "hdiutil attach failed"; exit 4; }
src=$(find "$work/mnt" -maxdepth 1 -name '*.app' | head -1)
app="/Applications/$(basename "${src:-none.app}")"
[[ -n "$src" ]] && sudo -n rm -rf "$app" && sudo -n ditto "$src" "$app"
hdiutil detach -force "$work/mnt" >/dev/null 2>&1 || true
[[ -n "$src" && -d "$app" ]] || { finish "the Nightly's DMG holds no app"; exit 4; }
codesign --verify --deep --strict "$app" || { finish "the Nightly's signature does not verify"; exit 4; }
sudo -n xattr -cr "$app"
cli="$app/Contents/Resources/bin/cmux"
[[ -x "$cli" ]] || { finish "the Nightly has no CLI at Contents/Resources/bin/cmux"; exit 4; }

note "grant"
# Who TCC asks about: the app, every executable it ships, the shell and Python that start the agent and
# the fixtures. That includes each nested app's executables: the Computer Use worker runs as
# Contents/Library/cmux Helper.app/Contents/MacOS/cmux-screen-sharing (#48865), and a grant list that
# missed it left every trial of a full run refusing with "the accessibility permission is not granted".
grants=(/bin/bash "$work/python/bin/python$(pin bench_v2 python version | cut -d. -f1-2)")
while IFS= read -r exe; do grants+=("$exe"); done < <({
  find "$app/Contents/MacOS" "$app/Contents/Resources/bin" -maxdepth 1 -type f -perm -u+x
  find "$app/Contents" -mindepth 2 -type f -perm -u+x -path '*.app/Contents/MacOS/*'
} 2>/dev/null | sort -u)
bash "$here/tcc-grant.sh" "${grants[@]}" || { bash "$here/tcc-grant.sh" --diagnose >"$out/cueval/tcc-diagnose.txt" 2>&1; finish "tcc-grant.sh failed (cueval/tcc-diagnose.txt)"; exit 4; }

# A fresh guest has never finished the app's first-run onboarding, whose full-screen windows (window
# layers 26-30) cover every app window, the agent cursor's panel too: agent_cursor_visible and
# agent_cursor_animates read no cursor pixels although the cursor was drawn. A person's Mac finished it
# long ago; mark it finished (FirstLaunchOnboarding.finishedKey) before the first launch.
app_id=$(defaults read "$app/Contents/Info" CFBundleIdentifier 2>/dev/null || echo com.cmuxterm.app.nightly)
defaults write "$app_id" onboarding.v2.finished -bool true
echo "$app_id onboarding.v2.finished=$(defaults read "$app_id" onboarding.v2.finished 2>/dev/null || echo unset)"

note "open"
open -g "$app" || { finish "open $app failed"; exit 4; }
sock="${TMPDIR:-/tmp}/cmux-tui-$(id -u)/cmux-app-nightly.sock"
for _ in $(seq 1 60); do [[ -S "$sock" ]] && break; sleep 2; done
[[ -S "$sock" ]] || { ls -la "$(dirname "$sock")" 2>&1; finish "the Nightly's daemon socket did not appear in 120 s ($sock)"; exit 4; }
"$cli" --version 2>&1 | head -1

note "doctor"
# Computer Use must be able to capture and send input before any trial runs: a grant that did not
# take otherwise shows up as 60 refusals scored as failures. The worker starts after the daemon, so
# the doctor gets 60 s; a failing doctor stops the run with its fix lines and tccd's view of the grants.
doctor_ok=0
for _ in $(seq 1 20); do
  "$cli" computer-use doctor >"$out/cueval/doctor.txt" 2>&1 && { doctor_ok=1; break; }
  sleep 3
done
cat "$out/cueval/doctor.txt"
(( doctor_ok )) || { bash "$here/tcc-grant.sh" --diagnose >"$out/cueval/tcc-diagnose.txt" 2>&1; finish "cmux computer-use doctor fails after the grants (cueval/doctor.txt, cueval/tcc-diagnose.txt)"; exit 4; }

cu_command="[\"$cli\", \"computer-use\", \"mcp\"]"
if [[ -n "$cu_cli" ]]; then
  note "cu-cli"
  # The bridge at cu_cli= answers tools/list from its own catalog and sends each call to the Nightly's
  # worker, found through the Nightly's daemon: CMUX_TUI_SOCKET names it, since an acpmux outside the
  # app bundle would otherwise look for the main session. A run asked for cu_cli= never falls back.
  engine="$root/engines/cu-cli"
  [[ -f "$engine/unavailable" ]] && { finish "cu_cli=$cu_cli: $(cat "$engine/unavailable")"; exit 4; }
  [[ -x "$engine/acpmux" && "$(cat "$engine/sha" 2>/dev/null)" == "$cu_cli" ]] || { finish "cu_cli=$cu_cli: no acpmux at that sha in $engine"; exit 4; }
  bridge="$work/cu-cli-mcp"
  printf '#!/bin/bash\nexport CMUX_TUI_SOCKET=%q\nexec %q computer-use-mcp "$@"\n' "$sock" "$engine/acpmux" >"$bridge"
  chmod +x "$bridge"
  # What the agent will be told: tools/list from both bridges, kept with the results. Input stays open
  # 3 s so the answers come before the bridge sees the end of it.
  tools_list() {
    local init='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"cueval-probe","version":"0"}}}'
    { printf '%s\n' "$init" '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'; sleep 3; } | "$@" 2>/dev/null &
    local probe=$! n
    for n in $(seq 1 10); do kill -0 "$probe" 2>/dev/null || break; sleep 1; done
    kill "$probe" 2>/dev/null; wait "$probe" 2>/dev/null
  }
  tools_list "$cli" computer-use mcp >"$out/cueval/tools-nightly.jsonl"
  tools_list "$bridge" >"$out/cueval/tools-cu-cli.jsonl"
  grep -q '"tools"' "$out/cueval/tools-cu-cli.jsonl" || { finish "cu_cli=$cu_cli: its computer-use-mcp answered no tools/list (cueval/tools-cu-cli.jsonl)"; exit 4; }
  cmp -s "$out/cueval/tools-nightly.jsonl" "$out/cueval/tools-cu-cli.jsonl" && echo "cu-cli: tools/list is the Nightly's" || echo "cu-cli: tools/list differs from the Nightly's"
  cu_command="[\"$bridge\"]"
fi

export PATH="$app/Contents/Resources/bin:/opt/homebrew/bin:$PATH" CUEVAL_CMUX_BIN="$cli" CUEVAL_CMUX_TAG=nightly
export CUEVAL_CMUX_CU_COMMAND="$cu_command" CUEVAL_CLAUDE=/opt/homebrew/bin/claude

note "safari-windows"
# A web fixture's page must open in a window of its own (multi-agent runs two forms side by side); Safari's
# default opens a second page as a tab of the first window. TabCreationPolicy 0 is "Never" (always windows).
safari_pref="$HOME/Library/Containers/com.apple.Safari/Data/Library/Preferences/com.apple.Safari"
defaults write "$safari_pref" TabCreationPolicy -int 0 2>/dev/null || defaults write com.apple.Safari TabCreationPolicy -int 0 || true
echo "safari TabCreationPolicy=$(defaults read "$safari_pref" TabCreationPolicy 2>/dev/null || defaults read com.apple.Safari TabCreationPolicy 2>/dev/null || echo unset)"

note "tiers"
# No model: the tool tier (each tool against the fixtures, the agent cursor on screen) and the multi-agent
# tier (two scripted agents, leases off and on, parallel-no-thrash). A failing case is a result, not a stop.
tiers_status=0
for tier in tools multi-agent; do
  t0=$(date +%s)
  (cd "$root/evals/computer-use" && "$py" -m cueval "$tier" --arm cmux-cu --out "$work/tiers") || tiers_status=1
  echo "cueval $tier exited after $(( $(date +%s) - t0 )) s"
done
cp "$work/tiers/tool-tier.jsonl" "$work/tiers/multi-agent.jsonl" "$out/cueval/" 2>/dev/null
"$py" -I - "$out/cueval" <<'EOF'
import json, os, sys
for name in ("tool-tier", "multi-agent"):
    path = os.path.join(sys.argv[1], name + ".jsonl")
    if not os.path.isfile(path):
        print(f"{name}: no rows")
        continue
    rows = [json.loads(line) for line in open(path) if line.strip()]
    scored = [r for r in rows if not r.get("skipped")]
    failed = [r.get("case") or r.get("scenario") for r in scored if not r.get("ok")]
    print(f"{name}: {sum(bool(r.get('ok')) for r in scored)}/{len(scored)} ok, {len(rows) - len(scored)} skipped; failed: {failed}")
EOF
if [[ "$agent" == 0 ]]; then
  echo "agent=0: the agent tier does not run (the route did not answer)"
  finish
  exit "$tiers_status"
fi

note "cueval"
args=(--arms cmux-cu --agent claude --model opus --trials "$trials" --out "$work/out")
if [[ "$trials" == 3 && -z "$tasks" ]]; then
  # The registered run is exactly the prereg's task_ids. Read them by absolute path: this shell is not in
  # evals/computer-use, and a relative read that failed quietly passed --tasks "" (every macOS task, 24 by
  # 2026-12-16), so every registered run stopped at the digest check with 0 results.
  prereg="$root/evals/computer-use/prereg-cu-hill-climb-macos.json"
  reg_tasks=$("$py" -I -c 'import json, sys; print(",".join(json.load(open(sys.argv[1]))["task_ids"]))' "$prereg")
  [[ -n "$reg_tasks" ]] || { finish "could not read task_ids from $prereg"; exit 4; }
  args+=(--split all --prereg "$prereg" --tasks "$reg_tasks")
else
  args+=(--split dev ${tasks:+--tasks "$tasks"})
fi
"$py" -I -c 'import json, sys; print(json.dumps({"nightly_build": sys.argv[1], "nightly_commit": sys.argv[2], "cu_cli": sys.argv[3] or None, "trials": int(sys.argv[4]), "args": sys.argv[5:]}))' \
  "$build" "$commit" "$cu_cli" "$trials" "${args[@]}" >"$facts"
started=$(date +%s)
(cd "$root/evals/computer-use" && "$py" -m cueval run "${args[@]}")
status=$?
echo "cueval exited $status after $(( $(date +%s) - started )) s"
cp "$work/out/results.jsonl" "$work/out/calls.jsonl" "$out/cueval/" 2>/dev/null
touch "$out/cueval/results.jsonl" "$out/cueval/calls.jsonl"
cp "$work/out/prewarm.json" "$out/cueval/" 2>/dev/null  # the apps launched once before the first trial
cp "$work/out/api-errors.jsonl" "$out/cueval/" 2>/dev/null  # trials the model API ended, set aside and rerun
# each trial's agent stream (images already stripped to their sizes), so a failed trial's cause is readable
[[ -d "$work/out/logs" ]] && cp -R "$work/out/logs" "$out/cueval/logs" 2>/dev/null
echo "$(wc -l <"$out/cueval/results.jsonl" | tr -d ' ') results"
# A run that put a permission prompt on the screen is invalid, whatever the trials scored: tccd's log
# since the run began says which app asked for which service (tcc_prompts.py). Safari's silent
# preflights are not prompts.
sudo -n log show --start "$(date -r "$started" '+%Y-%m-%d %H:%M:%S')" --style compact --info --debug \
  --predicate 'subsystem == "com.apple.TCC"' >"$out/cueval/tcc.log" 2>&1
tcc_json=$(python3 -I "$here/tcc_prompts.py" "$out/cueval/tcc.log" "$out/cueval/results.jsonl" 2>"$out/cueval/tcc-reason.txt")
tcc_rc=$?
printf '%s\n' "$tcc_json" >"$out/cueval/tcc-prompts.json"
if [[ "$tcc_rc" == 6 ]]; then
  finish "INVALID RUN: a permission prompt was requested: $(cat "$out/cueval/tcc-reason.txt") (cueval/tcc-prompts.json, cueval/tcc.log)"
  exit 6
fi
finish
exit $status
