#!/usr/bin/env bash
# Keypress-to-glyph latency of a cmux NEXT terminal pane (the newest NEXT nightly), idle and under duress: the same
# outside-the-app harness as composer-key-latency.sh (keys injected with CGEventPostToPid, the first changed pixel of
# the window in ScreenCaptureKit frames, scripts/measure/composer-key-latency.swift), aimed at a terminal at a shell
# prompt instead of the composer (Leo, 2026-11-28, ask c-1105ee4cc6: "especially the typing-related speed
# ones, and especially the correctness of the layout shifts"), and at Ghostty's own window on the same Mac.
#   cmux-ci run --class isolated --measurement --display --label screen-eval-granted \
#     --script scripts/measure/terminal-key-latency.sh --ref <sha> [--arg=rounds=4] [--arg=per-round=10] \
#     [--arg=gap-ms=100] [--arg=dmg=nightly|https://...] [--arg=echo=cat|shell] [--arg=ghostty=latest|none|X.Y.Z] \
#     [--arg=vdisplay=120|0] \
#     --artifact .build/terminal-key-latency/report.json --artifact .build/terminal-key-latency/report.tgz --timeout 3600
# The run is on a virtual display at vdisplay= Hz (default 120, scripts/ci/frame-pacing/vdisplay.m; 0 keeps the
# console's own display). With echo=cat (the default) the typed pane runs `cat`, so each key is echoed by the tty
# and drawn by the terminal with no shell line editor in between; echo=shell types at the zsh prompt.
# Phases, one cmux from a fresh home (scripts/ci/fresh_home_launch_smoke.py): a new terminal tab split right, so the
# typed pane has a neighbour; then
#   cmux-terminal        the left pane idle, keys typed into the right one
#   ghostty              Ghostty's own window (ghostty= version from release.files.ghostty.org, a fresh home,
#                        `command = /bin/cat` when echo=cat), the same keys: the floor for the same renderer
#   cmux-terminal-flood  the left pane scrolling output without pause (`cat` of the word list in a loop) while the same
#                        keys are typed into the right one. The helper ignores tiles that change on their own in its
#                        quiet window before each round, so the flood's pane is not read as the key's change.
# Around each phase the panes' frames and grids are read (debug.surfaces) before and after the keys: a pane whose
# frame or grid moved while only keys were typed is a layout shift, printed as KEYLAT-LAYOUT <phase> moved <what>.
# Prints KEYLAT <phase> n <N> p50 <ms> p95 <ms> min <ms> hz <refresh>, KEYLAT-DEL for the deletes, and
# KEYLAT-LAYOUT <phase> still|moved ...; report.json has every sample.
# The helper captures windows and posts keys, and a fleet step's own processes hold neither Screen Recording nor
# Accessibility (step 67240c48 on an M4 Pro fleet Mac: "declined TCCs", every phase "blocked: no-echo"). So the driver runs
# through screen-stream-eval.sh granted-step=, inside CmuxScreenEvalLauncher.app's grants; --label
# screen-eval-granted picks a Mac whose launcher holds them.
# Exit 0: both phases measured; 1: fewer; 3: could not run (no GUI session, no download, no grants).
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
  args=()
  while IFS= read -r line; do args+=("$line"); done <"${2:?--granted FILE}"
  exec python3 -I ${args[@]+"${args[@]}"} 2>&1 # one stream: the launcher keeps only the end of stderr
fi
cd "$(dirname "$0")/../.." || exit 3
here="$PWD"
out="$here/.build/terminal-key-latency"
rm -rf "$out" && mkdir -p "$out/shots" && chmod -R 0777 "$out"
rounds=4 per_round=10 gap_ms=100 dmg=nightly echo_mode=cat ghostty=latest vdisplay=120
for arg in "$@"; do
  case "$arg" in
    rounds=*) rounds="${arg#rounds=}" ;;
    per-round=*) per_round="${arg#per-round=}" ;;
    gap-ms=*) gap_ms="${arg#gap-ms=}" ;;
    dmg=nightly|dmg=https://*) dmg="${arg#dmg=}" ;;
    echo=cat|echo=shell) echo_mode="${arg#echo=}" ;;
    ghostty=latest|ghostty=none) ghostty="${arg#ghostty=}" ;;
    ghostty=[0-9]*.[0-9]*.[0-9]*) ghostty="${arg#ghostty=}" ;;
    vdisplay=0|vdisplay=60|vdisplay=120) vdisplay="${arg#vdisplay=}" ;;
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
  [[ -n "${vd_pid:-}" ]] && kill "$vd_pid" 2>/dev/null  # the virtual display this script started, by its PID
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
  measure_download_nightly_dmg "$2" "$work/dl/$1.dmg" "terminal-key-latency/1" "KEYLAT" \
    && echo "KEYLAT-LOG $1 $(du -h "$work/dl/$1.dmg" | cut -f1) from $2"
}
unpack() { # unpack NAME: copies the DMG's one .app to apps/, prints its path
  local mount="$work/mnt/$1" app
  mkdir -p "$mount"
  # `yes` ends on SIGPIPE once hdiutil stops reading; under pipefail that would fail the attach.
  { yes || true; } | hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$mount" "$work/dl/$1.dmg" >/dev/null 2>&1 || return 1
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

ghostty_app=""
if [[ "$ghostty" == latest ]]; then
  ghostty="$(curl -fsSL --proto '=https' --retry 3 --retry-all-errors https://release.files.ghostty.org/appcast.xml \
    | grep -oE 'release\.files\.ghostty\.org/[0-9]+\.[0-9]+\.[0-9]+/Ghostty\.dmg' | cut -d/ -f2 | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)"
fi
if [[ "$ghostty" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  if fetch ghostty "https://release.files.ghostty.org/$ghostty/Ghostty.dmg" && ghostty_app="$(unpack ghostty)"; then
    facts "KEYLAT version ghostty $(version "$ghostty_app" CFBundleShortVersionString) ($(version "$ghostty_app" CFBundleVersion))"
  else
    echo "KEYLAT ghostty blocked: no Ghostty $ghostty download"; ghostty_app=""
  fi
fi

vd_pid=""
if (( vdisplay > 0 )); then
  vd="$work/vdisplay"
  mkdir -p "$vd/VDisplay.app/Contents/MacOS"
  if xcrun clang -fobjc-arc -O2 -Wno-deprecated-declarations -framework AppKit -framework CoreVideo \
      scripts/ci/frame-pacing/vdisplay.m -o "$vd/VDisplay.app/Contents/MacOS/VDisplay" 2> "$vd/clang.err"; then
    cp scripts/ci/frame-pacing/VDisplay-Info.plist "$vd/VDisplay.app/Contents/Info.plist"
    codesign -s - --force "$vd/VDisplay.app" 2>/dev/null || true
    "$vd/VDisplay.app/Contents/MacOS/VDisplay" "$vdisplay" 3600 main 1920x1200 > "$vd/out" 2> "$vd/err" &
    vd_pid=$!
    for _ in $(seq 20); do
      grep -q '^ready\|^error' "$vd/out" 2>/dev/null && break
      kill -0 "$vd_pid" 2>/dev/null || break
      sleep 1  # bounded wait for the helper's ready line
    done
    sleep 3  # new windows open on the virtual main display
  fi
  facts "KEYLAT display vdisplay=$vdisplay: $(grep -m1 '^ready\|^error' "$vd/out" 2>/dev/null || echo "never reported: $(tail -2 "$vd/err" "$vd/clang.err" 2>/dev/null | tr '\n' ' ')")"
fi

source scripts/ci/lib/signing-runtime-guard.sh
cmux_signing_runtime_guard || exit 3

# The driver: the smoke launches cmux from a fresh home and calls this once Home has rendered; it opens a new agent
# chat, launches Zed and Warp from their own fresh homes, runs the helper on the three, and stops what it started.
cat >"$work/bin/journey.py" <<'PY'
import json, os, socket, subprocess, sys, time
from pathlib import Path
here, out, work, keylat, rounds, per_round, gap_ms, dmg, echo_mode, ghostty_app = sys.argv[1:11]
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

def start_ghostty(app):
    """Ghostty from a fresh home of its own: no blink, no restored windows, `cat` as the command when echo=cat."""
    import signal  # noqa: F401
    home = Path(work) / "homes" / "ghostty"
    for sub in ("Library/Preferences", "Library/Application Support", "Library/Caches", ".config/ghostty", "tmp"):
        (home / sub).mkdir(parents=True, exist_ok=True)
    (home / ".zshrc").touch()
    config = ["cursor-style-blink = false", "window-save-state = never", "confirm-close-surface = false",
              "auto-update = off", "quit-after-last-window-closed = true", "shell-integration = none"]
    if echo_mode == "cat":
        config.append("command = /bin/cat")
    (home / ".config" / "ghostty" / "config").write_text("\n".join(config) + "\n")
    user = os.environ.get("USER") or os.environ.get("LOGNAME") or ""
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "TMPDIR": str(home / "tmp") + "/",
           "XDG_CONFIG_HOME": str(home / ".config"), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "USER": user,
           "LOGNAME": user, "LANG": "en_US.UTF-8", "SHELL": "/bin/zsh"}
    # Through LaunchServices (`open -n`), as a person starts it: Ghostty's binary started directly stays a CLI process
    # and never becomes an app (step 588836ae: alive, no NSRunningApplication, "blocked: not running").
    binary = str(Path(app) / "Contents" / "MacOS" / "ghostty")
    before = set(subprocess.run(["pgrep", "-f", binary], capture_output=True, text=True).stdout.split())
    log = str(Path(out) / "ghostty.log")
    argv = ["open", "-n", "-F", "--stdout", log, "--stderr", log]
    for key, value in env.items():
        argv += ["--env", f"{key}={value}"]
    opened = subprocess.run(argv + ["-a", str(app)], capture_output=True, text=True, timeout=60)
    pid = 0
    for _ in range(40):
        found = [int(p) for p in subprocess.run(["pgrep", "-f", binary], capture_output=True, text=True).stdout.split()
                 if p not in before]
        if found:
            pid = max(found)
            break
        time.sleep(0.25)  # harness: LaunchServices starts the process
    print(f"KEYLAT-LOG started ghostty pid {pid} (open exit {opened.returncode} {opened.stderr.strip()[:200]})", flush=True)
    return pid

def stop_ghostty(pid):
    import signal
    for sig, wait in ((signal.SIGTERM, 5), (signal.SIGKILL, 3)):
        try:
            os.kill(pid, sig)
        except OSError:
            return
        for _ in range(wait * 10):
            try:
                os.kill(pid, 0)
            except OSError:
                return
            time.sleep(0.1)  # harness: the process exits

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
    if echo_mode == "cat":
        typed = {"action": "terminal.sendText", "args": {"text": "clear; exec cat\r"}, "origin": "script"}
        if created_tab(right):
            typed["target"] = f"tab:{created_tab(right)}"
        print(f"KEYLAT-LOG cat in the typed pane: {json.dumps(rpc(socket_path, 'action.run', typed, timeout=30))[:300]}", flush=True)
        time.sleep(2)  # harness: cat is reading the tty
    codes = {"idle": measure("cmux-terminal", process.pid, socket_path)}
    if ghostty_app:
        ghostty = start_ghostty(ghostty_app)
        time.sleep(8)  # harness: Ghostty opens its first window
        if ghostty:
            codes["ghostty"] = subprocess.run([keylat, str(Path(out) / "keylat-ghostty.json"), str(Path(out) / "shots"),
                                               rounds, per_round, gap_ms, f"ghostty|{ghostty}|"], timeout=2400).returncode
            stop_ghostty(ghostty)
        else:
            print("KEYLAT ghostty blocked: no ghostty process after open", flush=True)
        subprocess.run(["osascript", "-e", f"tell application \"System Events\" to set frontmost of (first process whose unix id is {process.pid}) to true"],
                       timeout=10, capture_output=True)
        time.sleep(2)  # harness: cmux is in front again before the flood phase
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
printf '%s\n' "$work/bin/journey.py" "$here" "$out" "$work" "$work/bin/keylat" "$rounds" "$per_round" "$gap_ms" \
  "$work/dl/cmux.dmg" "$echo_mode" "$ghostty_app" >"$work/driver.args"
chmod 0644 "$work/driver.args"
GITHUB_WORKSPACE="$here" scripts/ci/frame-pacing/console-session.sh bash scripts/measure/screen-stream-eval.sh \
  granted-step=terminal-key-latency "granted-args=$work/driver.args" 2>&1 | tee "$out/run.log"
rc=${PIPESTATUS[0]}
if [ "$rc" = 3 ] && ! grep -q '^KEYLAT-LOG permissions' "$out/run.log"; then
  echo "KEYLAT could not run: no Screen Recording or Accessibility for this step or its launcher app (send it with --label screen-eval-granted)"
fi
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
