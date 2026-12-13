#!/usr/bin/env bash
# Keypress-to-glyph latency of a cmux NEXT terminal pane (the newest NEXT nightly), idle and under duress: the same
# outside-the-app harness as composer-key-latency.sh (keys injected with CGEventPostToPid, the first changed pixel of
# the window in ScreenCaptureKit frames, scripts/measure/composer-key-latency.swift), aimed at a terminal at a shell
# prompt instead of the composer (Leo, 2026-11-28, ask c-1105ee4cc6: "especially the fucking typing-related speed
# ones, and especially the fucking correctness of the fucking layout shifts").
#   cmux-ci run --class exclusive --measurement --display \
#     --script scripts/measure/terminal-key-latency.sh --ref <sha> [--arg=rounds=4] [--arg=per-round=10] \
#     [--arg=gap-ms=100] [--arg=dmg=nightly|https://...] \
#     --artifact .build/terminal-key-latency/report.json --artifact .build/terminal-key-latency/report.tgz --timeout 3600
# Phases, one cmux from a fresh home (scripts/ci/fresh_home_launch_smoke.py): a new terminal tab split right, so the
# typed pane has a neighbour; then
#   cmux-terminal        the left pane idle, keys typed into the right one
#   cmux-terminal-flood  the left pane scrolling output without pause (`cat` of the word list in a loop) while the same
#                        keys are typed into the right one. The helper ignores tiles that change on their own in its
#                        quiet window before each round, so the flood's pane is not read as the key's change.
# Around each phase the panes' frames and grids are read (debug.surfaces) before and after the keys: a pane whose
# frame or grid moved while only keys were typed is a layout shift, printed as KEYLAT-LAYOUT <phase> moved <what>.
# Prints KEYLAT <phase> n <N> p50 <ms> p95 <ms> min <ms> hz <refresh>, KEYLAT-DEL for the deletes, and
# KEYLAT-LAYOUT <phase> still|moved ...; report.json has every sample.
# Exit 0: both phases measured; 1: fewer; 3: could not run (no GUI session, no download).
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
here="$PWD"
out="$here/.build/terminal-key-latency"
rm -rf "$out" && mkdir -p "$out/shots" && chmod -R 0777 "$out"
rounds=4 per_round=10 gap_ms=100 dmg=nightly
for arg in "$@"; do
  case "$arg" in
    rounds=*) rounds="${arg#rounds=}" ;;
    per-round=*) per_round="${arg#per-round=}" ;;
    gap-ms=*) gap_ms="${arg#gap-ms=}" ;;
    dmg=nightly|dmg=https://*) dmg="${arg#dmg=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ "$rounds" =~ ^[0-9]+$ ]] && (( rounds >= 1 && rounds <= 10 )) || { echo "rounds= must be 1 to 10" >&2; exit 2; }
[[ "$per_round" =~ ^[0-9]+$ ]] && (( per_round >= 1 && per_round <= 30 )) || { echo "per-round= must be 1 to 30" >&2; exit 2; }
[[ "$gap_ms" =~ ^[0-9]+$ ]] && (( gap_ms >= 30 && gap_ms <= 1000 )) || { echo "gap-ms= must be 30 to 1000" >&2; exit 2; }

# A cancelled or timed-out step gets SIGTERM, which skips an EXIT trap unless the signal is trapped.
trap 'exit 143' TERM; trap 'exit 130' INT; trap 'exit 129' HUP
work="$(mktemp -d "${TMPDIR:-/tmp}/terminal-key-latency.XXXXXX")"
chmod 0755 "$work"
mkdir -p "$work/bin" "$work/dl" "$work/apps" "$work/mnt" "$work/homes"
chmod 0777 "$work/homes" # the driver may run as the console user (console-session.sh)
domains_made=()
cleanup() {
  local code=$?
  for mount in "$work"/mnt/*; do [ -d "$mount" ] && hdiutil detach -quiet -force "$mount" >/dev/null 2>&1; done
  for domain in ${domains_made[@]+"${domains_made[@]}"}; do
    defaults read "$domain" >/dev/null 2>&1 && defaults delete "$domain" >/dev/null 2>&1 && echo "KEYLAT-LOG removed preference domain $domain"
  done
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

fetch() { # fetch NAME URL: the DMG at dl/NAME.dmg
  curl -fsSL --proto '=https' --retry 3 --retry-all-errors -A terminal-key-latency/1 -o "$work/dl/$1.dmg" "$2" \
    && echo "KEYLAT-LOG $1 $(du -h "$work/dl/$1.dmg" | cut -f1) from $2"
}
unpack() { # unpack NAME: copies the DMG's one .app to apps/, prints its path
  local mount="$work/mnt/$1" app
  mkdir -p "$mount"
  yes | hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$mount" "$work/dl/$1.dmg" >/dev/null 2>&1 || return 1
  app="$(find "$mount" -maxdepth 1 -name '*.app' -print -quit)"
  [ -n "$app" ] && ditto "$app" "$work/apps/$(basename "$app")"
  hdiutil detach -quiet -force "$mount" >/dev/null 2>&1
  rm -f "$work/dl/$1.dmg"
  [ -n "$app" ] && echo "$work/apps/$(basename "$app")"
}
version() { [[ -f "$1/Contents/Info.plist" ]] || return 0; /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null; }

if [[ "$dmg" == nightly ]]; then
  dmg="$(curl -fsSL --proto '=https' --retry 3 --retry-all-errors -H "Cache-Control: no-cache" https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "KEYLAT no nightly DMG in the feed"; exit 3; }
fetch cmux "$dmg" || { echo "KEYLAT cmux download failed"; exit 3; }
facts "KEYLAT version cmux-dmg $(basename "$dmg")"

source scripts/ci/lib/signing-runtime-guard.sh
cmux_signing_runtime_guard || exit 3

# The driver: the smoke launches cmux from a fresh home and calls this once Home has rendered; it opens a new agent
# chat, launches Zed and Warp from their own fresh homes, runs the helper on the three, and stops what it started.
cat >"$work/bin/journey.py" <<'PY'
import json, os, socket, subprocess, sys, time
from pathlib import Path
here, out, work, keylat, rounds, per_round, gap_ms, dmg = sys.argv[1:9]
sys.path.insert(0, os.path.join(here, "scripts", "ci"))
import fresh_home_launch_smoke as smoke  # noqa: E402

def rpc(sock_path, method, params=None, timeout=30.0):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(str(sock_path))
            conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            buf = b""
            while b"\n" not in buf:
                chunk = conn.recv(1 << 22)
                if not chunk:
                    break
                buf += chunk
        reply = json.loads(buf.split(b"\n", 1)[0])
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    except (OSError, ValueError) as error:
        return {"error": str(error)}

def created_tab(reply):
    found = [str(item) for item in (reply or {}).get("created", []) if str(item).startswith("tab_")] if isinstance(reply, dict) else []
    return found[0] if found else None

def panes(socket_path):
    """Each terminal pane's frame and grid, the layout a typed key must leave alone."""
    result = rpc(socket_path, "debug.surfaces") or {}
    rows = []
    for window in result.get("windows") or [] if isinstance(result, dict) else []:
        for pane in window.get("panes") or []:
            surface = pane.get("surface") or {}
            rows.append({"frame": pane.get("frame"), "grid": pane.get("grid"), "fit_grid": surface.get("fit_grid"),
                         "drawn_grid": surface.get("drawn_grid")})
    return rows

def measure(name, pid, socket_path):
    before = panes(socket_path)
    done = subprocess.run([keylat, str(Path(out) / f"keylat-{name}.json"), str(Path(out) / "shots"), rounds, per_round,
                           gap_ms, f"{name}|{pid}|"], timeout=2400)
    after = panes(socket_path)
    moved = [f"pane {i}: {json.dumps(a)} -> {json.dumps(b)}" for i, (a, b) in enumerate(zip(before, after)) if a != b]
    if len(before) != len(after):
        moved.append(f"{len(before)} panes -> {len(after)}")
    if not before:
        print(f"KEYLAT-LAYOUT {name} unread: debug.surfaces gave no panes", flush=True)
    else:
        print(f"KEYLAT-LAYOUT {name} {'moved ' + '; '.join(moved) if moved else 'still'} ({len(before)} panes)"[:900], flush=True)
    return done.returncode

def journey(process, socket_path, env, app, run_out, report):
    import plistlib
    with open(Path(app) / "Contents" / "Info.plist", "rb") as handle:
        info = plistlib.load(handle)
    print(f"KEYLAT version cmux {info.get('CFBundleShortVersionString')} ({info.get('CFBundleVersion')}) "
          f"{info.get('CFBundleIdentifier')}", flush=True)
    left = rpc(socket_path, "action.run", {"action": "newTab", "focus": True, "origin": "script"}, timeout=60)
    print(f"KEYLAT-LOG cmux new terminal: {json.dumps(left)[:300]}", flush=True)
    time.sleep(3)  # harness: the shell draws its prompt
    right = rpc(socket_path, "action.run", {"action": "splitRight", "focus": True, "origin": "script"}, timeout=60)
    print(f"KEYLAT-LOG cmux split right: {json.dumps(right)[:300]}", flush=True)
    time.sleep(4)  # harness: the new pane's shell draws its prompt and takes the caret
    codes = {"idle": measure("cmux-terminal", process.pid, socket_path)}
    left_tab = created_tab(left)
    flood = {"action": "terminal.sendText", "args": {"text": "while :; do cat /usr/share/dict/words; done\r"}, "origin": "script"}
    if left_tab:
        flood["target"] = f"tab:{left_tab}"
        sent = rpc(socket_path, "action.run", flood, timeout=30)
        print(f"KEYLAT-LOG flood in {left_tab}: {json.dumps(sent)[:300]}", flush=True)
        time.sleep(2)  # harness: the flood is running before the keys
        codes["flood"] = measure("cmux-terminal-flood", process.pid, socket_path)
        rpc(socket_path, "action.run", {"action": "terminal.sendText", "target": f"tab:{left_tab}",
                                         "args": {"text": "\x03"}, "origin": "script"}, timeout=30)
    else:
        print("KEYLAT cmux-terminal-flood blocked: newTab returned no tab id for the flood pane", flush=True)
    report["keylat_exit"] = codes
    return []

smoke.AFTER_RENDER = journey
sys.exit(smoke.main(["--dmg", dmg, "--out", str(Path(out) / "cmux-smoke"), "--seconds", "5", "--startup-timeout", "120"]))
PY
GITHUB_WORKSPACE="$here" scripts/ci/frame-pacing/console-session.sh python3 -I "$work/bin/journey.py" \
  "$here" "$out" "$work" "$work/bin/keylat" "$rounds" "$per_round" "$gap_ms" "$work/dl/cmux.dmg" 2>&1 \
  | tee "$out/run.log"
rc=${PIPESTATUS[0]}
echo "KEYLAT-LOG driver exit $rc"

# report.json: the helper's numbers plus the host and versions this script printed.
python3 -I - "$out" <<'PY'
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
report["lines"] = [line for line in log.splitlines() if re.match(r"KEYLAT(-DEL|-LAYOUT)? |KEYLAT version ", line)]
(out / "report.json").write_text(json.dumps(report, indent=2, sort_keys=True))
PY
tar -czf "$work/report.tgz" -C "$out" . 2>/dev/null && mv "$work/report.tgz" "$out/report.tgz"
measured="$(grep -cE '^KEYLAT cmux-terminal(-flood)? n [0-9]+ p50 [0-9]' "$out/run.log" 2>/dev/null)"
(( measured >= 2 )) && exit 0
exit 1
