#!/usr/bin/env bash
# Drop-to-chip latency of the cmux NEXT chat composer for a 30 s screen recording dragged from a Finder window on the
# Desktop, the way Leo does it (2026-11-28: "It is a 30-second screen share video that I drag from the desktop in the
# Finder to the Composer."), measured from outside the app on a fleet Mac with one harness for before and after.
#   cmux-ci run --class exclusive --measurement --display \
#     --script scripts/measure/composer-drop-latency.sh --ref <sha> [--arg=runs=4] [--arg=dmg=nightly|https://...|/path.dmg] \
#     --artifact .build/composer-drop-latency/report.json --artifact .build/composer-drop-latency/report.tgz --timeout 2400
#   runs=N        drops of a fresh file each (1 to 10, default 4), then the last file dropped twice more ("same")
#   seconds=S     the movie's length (default 30); size=WxH (default 2880x1800, a Retina screen recording)
#   dmg=          the cmux NEXT DMG: nightly (the NIGHTLY feed's newest, default), one https URL, or a local .dmg
#                 (a branch build, for the after number)
# The helper (scripts/measure/composer-drop-latency.swift) writes the movie with AVAssetWriter (H.264, 12 Mbit/s,
# moving windows and text), and for each drop, all through the host's CuaDriver daemon (`cua-driver call`: it holds
# Accessibility and Screen Recording on the GUI capture minis; the step's own process holds neither): finds the file's
# item in a Finder window (revealed with `open -R`) in CuaDriver's accessibility tree, drags it in one `drag` call
# onto the composer of a new agent chat, and polls CuaDriver stills of the cmux window as fast as it answers (the
# sampling interval is in the result): chip_ms (the first frame where the attachment is drawn) and settle_ms (from
# which the composer stays as it ends, poster included). `log stream` of the cmux process runs around every drop;
# DROPLAT-TIMELINE lines give the drop's key log lines in ms from the release.
# Prints DROPLAT <label> chip_ms <ms> settle_ms <ms> ...; report.json has every run, its frame timeline and the cmux
# log lines of the drop's first 10 s; report.tgz adds screenshots (before, chip, settled) and the logs.
# It removes what it made (the movies and their Desktop folder, the download, the helper); not the account's files.
# Exit 0: every drop measured; 1: some not; 3: could not run (no GUI session, no CuaDriver or its grants, no download,
# no helper).
set -uo pipefail
_cmux_measure_dmg_cache="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/measure/nightly-dmg-cache.sh"
if [[ -f "$_cmux_measure_dmg_cache" ]]; then
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  . "$_cmux_measure_dmg_cache"
else
  measure_download_nightly_dmg() { curl -fsSL --proto "=https" --retry 3 --retry-all-errors -A "${3:-cmux-measure/1}" -o "$2" "$1"; }
fi
cd "$(dirname "$0")/../.." || exit 3
here="$PWD"
out="$here/.build/composer-drop-latency"
rm -rf "$out" && mkdir -p "$out/shots" "$out/logs" && chmod -R 0777 "$out"
runs=4 seconds=30 size=2880x1800 dmg=nightly
for arg in "$@"; do
  case "$arg" in
    runs=*) runs="${arg#runs=}" ;;
    seconds=*) seconds="${arg#seconds=}" ;;
    size=*) size="${arg#size=}" ;;
    dmg=nightly|dmg=https://*|dmg=/*.dmg) dmg="${arg#dmg=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ "$runs" =~ ^[0-9]+$ ]] && (( runs >= 1 && runs <= 10 )) || { echo "runs= must be 1 to 10" >&2; exit 2; }
[[ "$seconds" =~ ^[0-9]+$ ]] && (( seconds >= 1 && seconds <= 600 )) || { echo "seconds= must be 1 to 600" >&2; exit 2; }
[[ "$size" =~ ^[0-9]+x[0-9]+$ ]] || { echo "size= must be WxH" >&2; exit 2; }

trap 'exit 143' TERM; trap 'exit 130' INT; trap 'exit 129' HUP
work="$(mktemp -d "${TMPDIR:-/tmp}/composer-drop-latency.XXXXXX")"
chmod 0777 "$work"
mkdir -p "$work/bin" "$work/dl"
chmod 0777 "$work/dl"
cleanup() {
  local code=$?
  rm -rf "$work"
  echo "DROPLAT-LOG disk free after: $(df -h "$here" | awk 'NR==2 {print $4}')"
  exit "$code"
}
trap cleanup EXIT

facts() { echo "$*" | tee -a "$out/facts.log"; }
facts "DROPLAT host $(hostname -s) chip=\"$(sysctl -n machdep.cpu.brand_string)\" macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)) session $(launchctl managername)"
if ! session="$(python3 scripts/cmux-next/bench_launch.py session 2>&1)"; then
  echo "DROPLAT no-gui-session: $session" >&2
  exit 3
fi

# CuaDriver answers and holds both grants, before the build and the download (an ungranted Mac exits at once).
cua="/Applications/CuaDriver.app/Contents/MacOS/cua-driver"
[ -x "$cua" ] || cua="$(command -v cua-driver || true)"
if [ -z "$cua" ] || [ ! -x "$cua" ]; then
  facts "DROPLAT blocked: host preflight: CuaDriver is missing (no /Applications/CuaDriver.app, no cua-driver on PATH)"
  exit 3
fi
realhome="$(python3 -I -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')"
granted="$(env -u CFFIXED_USER_HOME HOME="$realhome" "$cua" call check_permissions '{}' 2>&1 | head -c 4000)"
facts "DROPLAT cuadriver $cua $(printf '%s' "$granted" | tr '\n' ' ' | head -c 300)"
if ! printf '%s' "$granted" | python3 -I -c '
import json, sys
def dig(o, k):
    if isinstance(o, dict):
        if k in o:
            return o[k]
        o = list(o.values())
    for v in o if isinstance(o, list) else []:
        hit = dig(v, k)
        if hit is not None:
            return hit
    return None
try:
    reply = json.loads(sys.stdin.read())
except ValueError:
    sys.exit(1)
sys.exit(0 if dig(reply, "accessibility") is True and dig(reply, "screen_recording") is True else 1)'; then
  facts "DROPLAT blocked: host preflight: CuaDriver has no Accessibility or Screen Recording grant ($(printf '%s' "$granted" | tr '\n' ' ' | head -c 300))"
  exit 3
fi

swiftc -O -swift-version 5 -o "$work/bin/droplat" scripts/measure/composer-drop-latency.swift 2>&1 | tail -n 30
[ -x "$work/bin/droplat" ] || { echo "DROPLAT could not build the helper"; exit 3; }
chmod 0755 "$work/bin" "$work/bin/droplat"

if [[ "$dmg" == nightly ]]; then
  dmg="$(curl -fsSL --proto '=https' --retry 3 --retry-all-errors -H "Cache-Control: no-cache" https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
if [[ "$dmg" == https://* ]]; then
  measure_download_nightly_dmg "$dmg" "$work/dl/cmux.dmg" "composer-drop-latency/1" "DROPLAT" \
    || { echo "DROPLAT cmux download failed: $dmg"; exit 3; }
elif [[ -f "$dmg" ]]; then
  cp "$dmg" "$work/dl/cmux.dmg"
else
  echo "DROPLAT no DMG: '$dmg'"; exit 3
fi
chmod 0644 "$work/dl/cmux.dmg"
facts "DROPLAT version cmux-dmg $(basename "$dmg") $(du -h "$work/dl/cmux.dmg" | cut -f1)"

source scripts/ci/lib/signing-runtime-guard.sh
cmux_signing_runtime_guard || exit 3

# The driver runs in the console session (the Desktop, Finder and the drag are that user's). The smoke launches cmux
# from a fresh home and calls journey() once Home has rendered.
cat >"$work/bin/journey.py" <<'PY'
import json, os, pwd, re, shutil, socket, subprocess, sys, time
from pathlib import Path
here, out, work, droplat, runs, seconds, size, dmg = sys.argv[1:9]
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

def say(text):
    print(text, flush=True)

desktop = Path(pwd.getpwuid(os.getuid()).pw_dir) / "Desktop"
folder = desktop / f"cmux-drop-latency-{os.getpid()}"   # made here, removed here; nothing else on the Desktop is touched

def log_lines(pid, since_unix, path):
    """The cmux log lines from 1 s before the drop to its end, each with ms from the mouse-up."""
    lines = []
    try:
        for raw in Path(path).read_text(errors="replace").splitlines():
            try:
                entry = json.loads(raw)
            except ValueError:
                continue
            stamp = entry.get("timestamp", "")
            try:
                # 2026-11-29 01:00:00.123456+0000
                from datetime import datetime
                t = datetime.strptime(stamp[:26] + stamp[26:].replace(":", ""), "%Y-%m-%d %H:%M:%S.%f%z").timestamp()
            except ValueError:
                continue
            if t < since_unix - 1:
                continue
            lines.append({"ms": round((t - since_unix) * 1000, 1), "subsystem": entry.get("subsystem", ""),
                          "category": entry.get("category", ""), "message": (entry.get("eventMessage") or "")[:400]})
    except OSError:
        pass
    return lines

KEY_LOG = re.compile(r"drag|drop|attach|poster|thumbnail|chip|composer|pasteboard|promise|upload|file|asset|video|movie", re.I)

def drop(pid, label, file_path, report, target="middle"):
    try:
        subprocess.run(["open", "-R", str(file_path)], timeout=60)
    except subprocess.TimeoutExpired:
        # A busy Finder can take long to answer the reveal; the helper looks for the window itself.
        print(f"DROPLAT-LOG {label}: open -R took over 60 s", flush=True)
    time.sleep(2.5)  # harness: Finder opens the window and selects the item
    log_path = Path(out) / "logs" / f"{label}.ndjson"
    with open(log_path, "wb") as handle:
        stream = subprocess.Popen(["log", "stream", "--style", "ndjson", "--level", "debug", "--process", str(pid)],
                                  stdout=handle, stderr=subprocess.DEVNULL, start_new_session=True)
        time.sleep(1.0)
        result_path = Path(out) / f"{label}.json"
        done = subprocess.run([droplat, "drop", str(result_path), str(Path(out) / "shots"), str(pid), str(file_path), label, "20", target],
                              timeout=420)
        stream.terminate()
        try:
            stream.wait(timeout=5)
        except subprocess.TimeoutExpired:
            stream.kill()
    try:
        result = json.loads(result_path.read_text())
    except (OSError, ValueError):
        result = {"label": label, "status": f"helper exit {done.returncode}, no result"}
    if result.get("mouse_up_unix"):
        result["log"] = log_lines(pid, result["mouse_up_unix"], log_path)
        result["log_count"] = len(result["log"])
        # The drop's key log lines (drag, drop, attachment, poster, file reads) in ms from the release.
        key = [line for line in result["log"] if line["ms"] >= -1000 and KEY_LOG.search(line["message"] + " " + line["category"])]
        result["log_key"] = key[:200]
        for line in key[:40]:
            say(f"DROPLAT-TIMELINE {label} {line['ms']:+.1f}ms {line['subsystem']}/{line['category']}: {line['message'][:200]}")
        if result["log"]:
            last = result["log"][-1]
            say(f"DROPLAT-TIMELINE {label} {len(result['log'])} lines, {len(key)} key, last at {last['ms']:+.1f}ms")
    report.setdefault("runs", []).append(result)

def new_chat(socket_path):
    reply = rpc(socket_path, "action.run", {"action": "palette.newAgentChat", "args": {}, "focus": True, "origin": "script"}, timeout=60)
    say(f"DROPLAT-LOG new agent chat: {json.dumps(reply)[:300]}")
    time.sleep(6)  # harness: the chat page loads and the composer shows

def journey(process, socket_path, env, app, run_out, smoke_report):
    import plistlib
    with open(Path(app) / "Contents" / "Info.plist", "rb") as handle:
        info = plistlib.load(handle)
    say(f"DROPLAT version cmux {info.get('CFBundleShortVersionString')} ({info.get('CFBundleVersion')}) {info.get('CFBundleIdentifier')}")
    report = {"cmux_version": f"{info.get('CFBundleShortVersionString')} ({info.get('CFBundleVersion')})", "runs": []}
    w, h = size.split("x")
    folder.mkdir(parents=True, exist_ok=False)
    made = []
    try:
        base = folder / ".base.mov.tmp"  # a dot name: Finder does not show it, so only the movie under test is an item
        subprocess.run([droplat, "make", str(base), seconds, w, h], timeout=900, check=False)
        if not base.exists():
            say("DROPLAT blocked: could not make the movie")
            return []
        report["movie_bytes"] = base.stat().st_size
        last = None
        for index in range(int(runs)):
            # A fresh file each time: a copy (not a clone) with a new name, as a new recording would be.
            path = folder / f"Screen Recording 2026-11-29 at 1.00.{index:02d} AM.mov"
            shutil.copyfile(base, path)
            made.append(path)
            new_chat(socket_path)
            # NIGHTLY has two composers (the Chief page's and the agent chat's): alternate, so both get numbers.
            target = ("chief", "agent")[index % 2]
            if last is not None:
                # Hide the last pass's movie under a dot name, so Finder shows one recording as on Leo's Desktop.
                last.rename(folder / f".droplat-{last.name}")
            drop(process.pid, f"fresh{index + 1}-{target}", path, report, target)
            last = path
        for again, target in ((1, "chief"), (2, "agent")):
            new_chat(socket_path)
            drop(process.pid, f"same{again}-{target}", last, report, target)
    finally:
        (Path(out) / "droplat.json").write_text(json.dumps(report, indent=2, sort_keys=True))
        # The helper hides a movie under a dot name while it pictures the folder; a stopped helper can leave it so.
        # Finder writes .DS_Store into the folder it showed (this run made the folder, so its .DS_Store is ours too).
        for path in made + [folder / f".droplat-{p.name}" for p in made] + [folder / ".base.mov.tmp", folder / ".DS_Store"]:
            try:
                path.unlink()
            except OSError:
                pass
        try:
            folder.rmdir()
        except OSError as error:
            say(f"DROPLAT-LOG left {folder}: {error}")
    return []

smoke.AFTER_RENDER = journey
sys.exit(smoke.main(["--dmg", dmg, "--out", str(Path(out) / "cmux-smoke"), "--seconds", "5", "--startup-timeout", "120"]))
PY
GITHUB_WORKSPACE="$here" scripts/ci/frame-pacing/console-session.sh python3 -I "$work/bin/journey.py" \
  "$here" "$out" "$work" "$work/bin/droplat" "$runs" "$seconds" "$size" "$work/dl/cmux.dmg" 2>&1 \
  | tee "$out/run.log"
rc=${PIPESTATUS[0]}
echo "DROPLAT-LOG driver exit $rc"

python3 -I - "$out" <<'PY'
import json, re, sys
from pathlib import Path
out = Path(sys.argv[1])
log = "".join((out / name).read_text(errors="replace") for name in ("facts.log", "run.log") if (out / name).exists())
try:
    report = json.loads((out / "droplat.json").read_text())
except (OSError, ValueError):
    report = {"runs": []}
report["lines"] = [line for line in log.splitlines() if re.match(r"DROPLAT ", line)]
(out / "report.json").write_text(json.dumps(report, indent=2, sort_keys=True))
PY
tar -czf "$work/report.tgz" -C "$out" . 2>/dev/null && mv "$work/report.tgz" "$out/report.tgz"
want=$(( runs + 2 ))
measured="$(grep -cE '^DROPLAT [a-z0-9]+ chip_ms [0-9]' "$out/run.log" 2>/dev/null)"
(( measured == want )) && exit 0
exit 1
