#!/usr/bin/env bash
# Keypress-to-glyph latency of Claude Code in a terminal against the chat composer of cmux NEXT (the newest NEXT
# nightly), on one Mac, with one harness, under the same duress: keys injected with CGEventPostToPid, the first
# changed pixel of the app's window found in ScreenCaptureKit frames (scripts/measure/composer-key-latency.swift,
# the helper of composer-key-latency.sh and terminal-key-latency.sh). The in-app rows
# (acp.<engine>.typing.to_frame) cannot time Claude Code; this does, from outside both alike.
#   cmux-ci run --class exclusive --measurement --display --label screen-eval-granted \
#     --script scripts/measure/claude-code-key-latency.sh --ref <sha> [--arg=rounds=4] [--arg=per-round=10] \
#     [--arg=gap-ms=100] [--arg=turns=2000] [--arg=rate=20] [--arg=duress=idle,stream,long-stream] \
#     [--arg=claude=2.1.332] [--arg=dmg=nightly|https://...] \
#     --artifact .build/claude-code-key-latency/report.json --artifact .build/claude-code-key-latency/report.tgz \
#     --timeout 3600
#   rounds=N      rounds per duress (1 to 10, default 4); every round types into each app in turn, the order rotating
#   per-round=N   measured 'm' + Delete pairs per app per round (1 to 30, default 10): N = rounds x per-round
#   gap-ms=MS     between keys (default 100: ten keys a second)
#   turns=N       turns of history under long-stream (default 2000, the size of `bun scripts/chat-sim.ts --long 2000`)
#   rate=N        chunks a second of the streaming reply (default 20; three words a chunk)
#   duress=LIST   idle (a fresh chat, nothing streaming), stream (a fresh chat, its reply streaming while the keys
#                 are typed), long-stream (the turns= history open, a reply streaming under it)
#   claude=V      the Claude Code release, checked against its release manifest
#   dmg=          the cmux NEXT DMG: nightly (the NIGHTLY feed's newest, default) or one https URL
#   sample=1      under stream and long-stream, `sample` the app, its Chromium helpers and WebContent while the composer's
#                 keys are typed (report.tgz keeps each report; KEYLAT-SAMPLE lines print each one's top of stack)
#   tunable=KEYS  Debug Settings toggles turned on for this launch only (a comma list, e.g.
#                 browserPage.drawKeysAtOnce), through an override file of this run's own: the row of a setting
#                 that is off by default, beside the default's row on the same Mac. Prints `KEYLAT tunables ...`
#   chatperf=1    under stream and long-stream, the chat page's own capture (`agent.chat.perf`) while the composer's
#                 keys are typed: each key's phases (queued, handler, frame script, render, after the frame) and every
#                 key at or over 60 ms with the long frames it waited behind and painted in (KEYLAT-CHATPERF lines;
#                 chatperf-<part>.json in report.tgz)
# The reply comes from scripts/measure/claude_code_key_latency_route.py: the Messages API on loopback with no model
# behind it, so no credential reaches the worker and both sides get the same text at the same pace. The history is
# scripts/measure/claude_code_key_latency_history.py: one conversation file, written once per home, that Claude
# Code resumes in the terminal (`claude --resume`) and cmux adopts (`acpmux chats open claude-code:ID`).
# Three inputs are typed into, each from its own fresh HOME:
#   claude-code-terminal-app    Claude Code's prompt in Terminal.app (the terminal every Mac has)
#   cmux-composer               the composer of a cmux NEXT chat whose agent is the same Claude Code
#   claude-code-cmux-terminal   Claude Code's prompt in a cmux NEXT terminal pane
# Prints, per duress (the names end -stream and -long-stream under those):
#   KEYLAT <input> n <N> p50 <ms> p95 <ms> min <ms> hz <refresh>   (KEYLAT-DEL for the deletes)
#   KEYLAT <input> blocked: <why>
#   KEYLAT-DURESS <duress> <part> streams <live> chunks <before> -> <after>   (the reply did stream under the keys)
#   KEYLAT-RIVAL <duress> claude-code-terminal-app p95 <ms> cmux-composer p95 <ms> ratio <x>
# report.json has every sample, the versions and the host; report.tgz adds screenshots and logs. Everything it
# makes is removed at the end; the checkout's .build/claude-code-key-latency keeps only the report.
# The helper captures windows and posts keys, and a fleet step's own processes hold neither Screen Recording nor
# Accessibility (step d881b809 on cmux12: every input "blocked: no-echo"). So the driver runs through
# screen-stream-eval.sh granted-step=, which runs it in place where the step holds both grants and inside
# CmuxScreenEvalLauncher.app (the fleet's granted app; its README says who may run there) where it does not:
# --label screen-eval-granted picks a Mac whose launcher holds them.
# Exit 0: Claude Code in Terminal.app and the cmux composer both measured under one duress; 1: not; 3: could not
# run (no GUI session, no download, no grants on this Mac).
set -uo pipefail
_cmux_measure_dmg_cache="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/measure/nightly-dmg-cache.sh"
if [[ -f "$_cmux_measure_dmg_cache" ]]; then
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  . "$_cmux_measure_dmg_cache"
else
  measure_download_nightly_dmg() { curl -fsSL --proto "=https" --retry 3 --retry-all-errors -A "${3:-cmux-measure/1}" -o "$2" "$1"; }
fi
if [[ "${1:-}" == --granted ]]; then
  # The driver itself, under the grants (screen-stream-eval.sh granted-step= calls this): its arguments, one a line.
  cd "$(dirname "$0")/../.." || exit 3
  args=()
  while IFS= read -r line; do args+=("$line"); done <"${2:?--granted FILE}"
  exec python3 -I scripts/measure/claude_code_key_latency.py ${args[@]+"${args[@]}"} 2>&1 # one stream: the launcher keeps only the end of stderr
fi
cd "$(dirname "$0")/../.." || exit 3
here="$PWD"
out="$here/.build/claude-code-key-latency"
rm -rf "$out" && mkdir -p "$out/shots" && chmod -R 0777 "$out"
rounds=4 per_round=10 gap_ms=100 dmg=nightly turns=2000 rate=20 duress=idle,stream,long-stream claude_version=2.1.332 sample=0 chatperf=0 tunable=
for arg in "$@"; do
  case "$arg" in
    rounds=*) rounds="${arg#rounds=}" ;;
    per-round=*) per_round="${arg#per-round=}" ;;
    gap-ms=*) gap_ms="${arg#gap-ms=}" ;;
    turns=*) turns="${arg#turns=}" ;;
    rate=*) rate="${arg#rate=}" ;;
    duress=*) duress="${arg#duress=}" ;;
    claude=*) claude_version="${arg#claude=}" ;;
    sample=0|sample=1) sample="${arg#sample=}" ;;
    chatperf=0|chatperf=1) chatperf="${arg#chatperf=}" ;;
    tunable=*) tunable="${arg#tunable=}" ;;
    dmg=nightly|dmg=https://*) dmg="${arg#dmg=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ "$rounds" =~ ^[0-9]+$ ]] && (( rounds >= 1 && rounds <= 10 )) || { echo "rounds= must be 1 to 10" >&2; exit 2; }
[[ "$per_round" =~ ^[0-9]+$ ]] && (( per_round >= 1 && per_round <= 30 )) || { echo "per-round= must be 1 to 30" >&2; exit 2; }
[[ "$gap_ms" =~ ^[0-9]+$ ]] && (( gap_ms >= 30 && gap_ms <= 1000 )) || { echo "gap-ms= must be 30 to 1000" >&2; exit 2; }
[[ "$turns" =~ ^[0-9]+$ ]] && (( turns >= 1 && turns <= 20000 )) || { echo "turns= must be 1 to 20000" >&2; exit 2; }
[[ "$rate" =~ ^[0-9]+$ ]] && (( rate >= 1 && rate <= 1000 )) || { echo "rate= must be 1 to 1000" >&2; exit 2; }
[[ -z "$tunable" || "$tunable" =~ ^[A-Za-z][A-Za-z0-9.]*(,[A-Za-z][A-Za-z0-9.]*)*$ ]] || { echo "tunable= is a list of Debug Settings keys" >&2; exit 2; }
[[ "$duress" =~ ^(idle|stream|long-stream)(,(idle|stream|long-stream))*$ ]] || { echo "duress= is a list of idle, stream, long-stream" >&2; exit 2; }
[[ "$claude_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "claude= must be a release like 2.1.332" >&2; exit 2; }

# A cancelled or timed-out step gets SIGTERM, which skips an EXIT trap unless the signal is trapped.
trap 'exit 143' TERM; trap 'exit 130' INT; trap 'exit 129' HUP
work="$(mktemp -d "${TMPDIR:-/tmp}/claude-code-key-latency.XXXXXX")"
chmod 0755 "$work"
mkdir -p "$work/bin" "$work/dl" "$work/homes" "$work/route"
chmod 0777 "$work/homes" # the driver may run as the console user (console-session.sh)
route_pid=""
cleanup() {
  local code=$?
  [ -n "$route_pid" ] && kill "$route_pid" 2>/dev/null
  rm -rf "$work"
  echo "KEYLAT-LOG disk free after: $(df -h "$here" | awk 'NR==2 {print $4}')"
  exit "$code"
}
trap cleanup EXIT

facts() { echo "$*" | tee -a "$out/facts.log"; }
facts "KEYLAT host $(hostname -s) chip=\"$(sysctl -n machdep.cpu.brand_string)\" macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)) session $(launchctl managername)"
echo "KEYLAT-LOG disk free before: $(df -h "$here" | awk 'NR==2 {print $4}')"
if ! session="$(python3 scripts/cmux-next/bench_launch.py session 2>&1)"; then
  echo "KEYLAT no-gui-session: $session" >&2
  exit 3
fi

# The helper first: a compile error costs no download.
swiftc -O -swift-version 5 -o "$work/bin/keylat" scripts/measure/composer-key-latency.swift 2>&1 | tail -n 30
[ -x "$work/bin/keylat" ] || { echo "KEYLAT could not build the helper"; exit 3; }

# Claude Code at the named release (the native build, checked against the release manifest), as
# local-chat-first-reply.sh takes it.
releases="https://downloads.claude.ai/claude-code-releases/$claude_version"
curl -fsSL --proto '=https' --retry 3 --retry-all-errors -m 60 -o "$work/dl/claude-manifest.json" "$releases/manifest.json" \
  || { echo "KEYLAT Claude Code $claude_version: no release manifest"; exit 3; }
want="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["platforms"]["darwin-arm64"]["checksum"])' "$work/dl/claude-manifest.json")"
curl -fsSL --proto '=https' --retry 3 --retry-all-errors -m 600 -o "$work/bin/claude" "$releases/darwin-arm64/claude" \
  || { echo "KEYLAT Claude Code $claude_version: download failed"; exit 3; }
[[ -n "$want" && "$(shasum -a 256 "$work/bin/claude" | awk '{print $1}')" == "$want" ]] || { echo "KEYLAT Claude Code $claude_version: sha256 mismatch"; exit 3; }
chmod 0755 "$work/bin/claude"
facts "KEYLAT version claude-code $("$work/bin/claude" --version 2>/dev/null | head -1)"
terminal_plist=/System/Applications/Utilities/Terminal.app/Contents/Info.plist
terminal_version=unknown
[[ -f "$terminal_plist" ]] && terminal_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$terminal_plist" 2>/dev/null || true)"
facts "KEYLAT version terminal-app $terminal_version"

if [[ "$dmg" == nightly ]]; then
  dmg="$(curl -fsSL --proto '=https' --retry 3 --retry-all-errors -H "Cache-Control: no-cache" https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "KEYLAT no nightly DMG in the feed"; exit 3; }
measure_download_nightly_dmg "$dmg" "$work/dl/cmux.dmg" "claude-code-key-latency/1" "KEYLAT" \
  || { echo "KEYLAT cmux download failed"; exit 3; }
facts "KEYLAT version cmux-dmg $(basename "$dmg")"

# The stand-in route: loopback only, stopped by the cleanup above.
python3 -I scripts/measure/claude_code_key_latency_route.py --port-file "$work/route/port" --seconds 900 --rate "$rate" \
  --log "$out/route.log" >"$out/route.out" 2>&1 &
route_pid=$!
for _ in $(seq 1 50); do [ -s "$work/route/port" ] && break; sleep 0.1; done # harness: the route binds its port
[ -s "$work/route/port" ] || { echo "KEYLAT the stand-in route did not start: $(tail -n 5 "$out/route.out")"; exit 3; }
route="http://127.0.0.1:$(cat "$work/route/port")"
facts "KEYLAT duress turns=$turns rate=$rate chunks/s list=$duress"

source scripts/ci/lib/signing-runtime-guard.sh
cmux_signing_runtime_guard || exit 3

printf '%s\n' "$here" "$out" "$work" "$work/bin/keylat" "$work/bin/claude" "$route" "$rounds" "$per_round" "$gap_ms" "$turns" \
  "$duress" "$claude_version" "$work/dl/cmux.dmg" "$sample" "$chatperf" "$tunable" >"$work/driver.args"
GITHUB_WORKSPACE="$here" scripts/ci/frame-pacing/console-session.sh bash scripts/measure/screen-stream-eval.sh \
  granted-step=claude-code-key-latency "granted-args=$work/driver.args" 2>&1 | tee "$out/run.log"
rc=${PIPESTATUS[0]}
no_grants=0
if [ "$rc" = 3 ] && ! grep -q '^KEYLAT-LOG permissions' "$out/run.log"; then
  no_grants=1
  echo "KEYLAT could not run: no Screen Recording or Accessibility for this step or its launcher app (send it with --label screen-eval-granted)"
fi
echo "KEYLAT-LOG driver exit $rc"

# report.json: the helper's numbers plus the host and versions this script printed, and the rival comparison.
python3 -I - "$out" <<'PY' | tee -a "$out/run.log"
import json, re, sys
from pathlib import Path
out = Path(sys.argv[1])
log = "".join((out / name).read_text(errors="replace") for name in ("facts.log", "run.log") if (out / name).exists())
report = {"apps": []}
for part in sorted(out.glob("keylat-*.json")):
    try:
        report["apps"] += json.loads(part.read_text()).get("apps", [])
    except (OSError, ValueError):
        pass
rows = {m.group(1): {"n": int(m.group(2)), "p50": float(m.group(3)), "p95": float(m.group(4))}
        for m in re.finditer(r"^KEYLAT ([a-z-]+) n (\d+) p50 ([\d.]+) p95 ([\d.]+)", log, re.M)}
report["rival"] = {}
# `rows` is what NOW reads (hq now_benches.RIVAL_TYPING_ROWS, published with `now_hand_measures.py step`): p95 ms of
# Claude Code in Terminal.app, the composer and Claude Code in a cmux terminal per duress, and the composer's ratio.
report["rows"] = []
for duress, suffix in (("idle", ""), ("stream", "-stream"), ("long-stream", "-long-stream")):
    rival, ours = rows.get("claude-code-terminal-app" + suffix), rows.get("cmux-composer" + suffix)
    if rival and ours:
        ratio = round(ours["p95"] / rival["p95"], 2) if rival["p95"] else None
        report["rival"][duress] = {"claude_code_terminal_app": rival, "cmux_composer": ours, "ratio_p95": ratio,
                                   "claude_code_cmux_terminal": rows.get("claude-code-cmux-terminal" + suffix)}
        in_pane = rows.get("claude-code-cmux-terminal" + suffix)
        for who, got in (("claude-code", rival), ("cmux-composer", ours), ("claude-code-cmux-pane", in_pane)):
            if got:
                report["rows"].append({"name": f"typing.rivals.{who}.{duress}.key_to_paint", "p95": got["p95"],
                                       "p50": got["p50"], "n": got["n"], "unit": "ms"})
        if ratio is not None:
            report["rows"].append({"name": f"typing.rivals.ratio.{duress}", "p95": ratio, "unit": "x"})
        print(f"KEYLAT-RIVAL {duress} claude-code-terminal-app p95 {rival['p95']} cmux-composer p95 {ours['p95']} ratio {ratio}")
report["lines"] = [line for line in log.splitlines() if re.match(r"KEYLAT(-DEL|-DURESS|-RIVAL|-CHATPERF)? |KEYLAT version ", line)]
(out / "report.json").write_text(json.dumps(report, indent=2, sort_keys=True))
PY
tar -czf "$work/report.tgz" -C "$out" . 2>/dev/null && mv "$work/report.tgz" "$out/report.tgz"
grep -qE '^KEYLAT-RIVAL ' "$out/run.log" 2>/dev/null && exit 0
[ "$no_grants" = 1 ] && exit 3
exit 1
