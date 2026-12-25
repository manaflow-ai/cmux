#!/usr/bin/env python3
"""cmux live --chromium: save Chromium renderer or Blink C++, and open cmux pages
run that build seconds after it links, with the app, its windows and every
session kept.

  chromium-live.py start  --build-host H --src SRC [--out OUT] [--target T]
                          [--edits DIR] [--app APP] [--foreground]
  chromium-live.py swap   FRAMEWORK_BINARY [--app APP]
  chromium-live.py respawn [--app APP] [--gpu]
  chromium-live.py stop
  chromium-live.py status [--json] [--if-used]

The engine is one framework (Contents/Frameworks/Chromium Embedded
Framework.framework). The app's own process maps it at launch and keeps that
mapping; every renderer, GPU and utility helper maps it when it starts. So:

1. `start` watches --edits (default: the checkout's .cmux-dev/chromium/), where
   a file at chromium/src/<path> is kept as <edits>/<path>. On each save the
   changed files go to the build host's warm tree over rsync (the tree's own
   copies are kept the first time and `stop` puts them back), and the host
   runs an incremental `autoninja -C OUT TARGET` (default target `libcef`).
2. When the framework binary changed, it comes back into a new folder per
   build (rsync, compressed, against the previous build, so only the delta
   crosses), is signed the way scripts/cmux-next/sign-cef.sh signs a dev build
   (ad hoc), and is renamed over the framework binary inside the running app.
   The app keeps the inode it mapped; new helpers map the new file.
3. `respawn` ends the app's renderer processes (extension processes stay;
   --gpu also ends the GPU process, which Chromium restarts on its own) and
   reloads every Chromium page with `cmux browser <tab> reload`. A reload
   after a renderer end keeps the page's history (browser-isolation.md).

`swap` does steps 2 and 3 for a framework built anywhere, for example the
`CEF_PATH` dist of a `cmux-ci build cef` job.

Browser-process code (the parts that run in the app process) needs an app
restart; `cmux live` hands that to the live-mode build swap. Pages running in
WebKit are untouched. Every cycle goes to the state folder's last.json and
history.jsonl, which `status` (and `cmux live status`) prints.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
import live_frames  # noqa: E402  (a frame of each swapped engine in the chat, RFD 0152)

FRAMEWORK_REL = Path("Contents/Frameworks/Chromium Embedded Framework.framework")
BINARY_NAME = "Chromium Embedded Framework"
# The framework binary as the build lays it out under the out dir (the link's own output is in obj/).
BUILT_BINARY_REL = f"{BINARY_NAME}.framework/Versions/A/{BINARY_NAME}"
STOP_WAIT_S = 900  # stop waits this long for a cycle in flight (a build) to finish
DEFAULT_TARGET = "libcef"
DEFAULT_OUT = "out/Release_GN_arm64"  # what the fleet CEF tree builds; the app links that build
SCAN_INTERVAL_S = 0.25


class LiveError(RuntimeError):
    pass


def log(message: str) -> None:
    print(f"chromium-live: {message}", file=sys.stderr, flush=True)


def state_dir() -> Path:
    if os.environ.get("CMUX_CHROMIUM_LIVE_STATE_DIR"):
        return Path(os.environ["CMUX_CHROMIUM_LIVE_STATE_DIR"])
    home = Path.home()
    if sys.platform == "darwin":
        return home / "Library/Caches/cmux-next/chromium-live"
    return Path(os.environ.get("XDG_CACHE_HOME") or home / ".cache") / "cmux-next/chromium-live"


def run(argv: list[str], *, input: bytes | None = None, check: bool = True,
        timeout: float | None = None) -> subprocess.CompletedProcess:
    proc = subprocess.run(argv, input=input, capture_output=True, timeout=timeout)
    if check and proc.returncode != 0:
        raise LiveError(f"{shlex.join(argv[:5])} ... exited {proc.returncode}: "
                        f"{proc.stderr.decode(errors='replace')[-1500:]}")
    return proc


# --- the app and its helpers ---------------------------------------------------------------------


_DEFAULT_SUBPROCESS_RUN = subprocess.run
_DEFAULT_RUN = run


def _linux_ps_table(proc: str = "/proc") -> list[tuple[int, int, str]]:
    procs: list[tuple[int, int, str]] = []
    try:
        with os.scandir(proc) as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                try:
                    with open(f"{proc}/{name}/stat", "rb") as fh:
                        stat_raw = fh.read()
                    with open(f"{proc}/{name}/cmdline", "rb") as fh:
                        cmd_raw = fh.read()
                except OSError:
                    continue
                if not cmd_raw:
                    continue
                rparen = stat_raw.rfind(b")")
                if rparen < 0:
                    continue
                fields = stat_raw[rparen + 2:].split()
                if len(fields) < 2 or not fields[1].isdigit():
                    continue
                args = cmd_raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", "replace")
                if args:
                    procs.append((int(name), int(fields[1]), args))
    except OSError:
        return []
    return procs


def _linux_pid_args(pid: int, proc: str = "/proc") -> str:
    try:
        with open(f"{proc}/{pid}/cmdline", "rb") as fh:
            raw = fh.read()
    except OSError:
        return ""
    return raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", "replace")


def parse_ps(text: str) -> list[tuple[int, int, str]]:
    procs = []
    for line in text.splitlines():
        bits = line.strip().split(None, 2)
        if len(bits) == 3 and bits[0].isdigit() and bits[1].isdigit():
            procs.append((int(bits[0]), int(bits[1]), bits[2]))
    return procs


def app_process(app: Path, procs: list[tuple[int, int, str]]) -> int:
    exe_dir = str(app / "Contents/MacOS") + "/"
    hits = [pid for pid, _, args in procs if args.startswith(exe_dir) and "--type=" not in args]
    if len(hits) != 1:
        raise LiveError(f"expected one running {app.name} from {app}, found {len(hits)}")
    return hits[0]


def helpers_to_end(procs: list[tuple[int, int, str]], app_pid: int, gpu: bool) -> list[int]:
    picked = []
    for pid, ppid, args in procs:
        if ppid != app_pid:
            continue
        if "--type=renderer" in args and "--extension-process" not in args:
            picked.append(pid)
        elif gpu and "--type=gpu-process" in args:
            picked.append(pid)
    return picked


def running_app() -> Path:
    """The running cmux app bundle that embeds Chromium (one, else --app is needed)."""
    if sys.platform == "linux" and run is _DEFAULT_RUN and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        procs = _linux_ps_table()
    else:
        procs = parse_ps(run(["ps", "-axww", "-o", "pid=,ppid=,args="], timeout=10).stdout.decode(errors="replace"))
    apps = set()
    for _, _, args in procs:
        if "--type=" in args or ".app/Contents/MacOS/" not in args:
            continue
        bundle = Path(args.split(".app/Contents/MacOS/", 1)[0] + ".app")
        if (bundle / FRAMEWORK_REL).is_dir() and "Helper" not in bundle.name:
            apps.add(bundle)
    if len(apps) != 1:
        raise LiveError(f"found {len(apps)} running cmux apps with Chromium; pass --app")
    return apps.pop()


def framework_binary(app: Path) -> Path:
    path = (app / FRAMEWORK_REL / BINARY_NAME).resolve()
    if not path.is_file():
        raise LiveError(f"{app} embeds no Chromium framework binary")
    return path


def swap_in(new_file: Path, dest: Path) -> None:
    """Sign a copy of new_file next to dest and rename it over dest."""
    tmp = dest.with_name(f".{dest.name}.live-{os.getpid()}")
    tmp.unlink(missing_ok=True)
    if run(["cp", "-c", str(new_file), str(tmp)], check=False).returncode != 0:
        shutil.copy2(new_file, tmp)
    os.chmod(tmp, 0o755)
    if sys.platform == "darwin":
        run(["codesign", "--force", "--sign", "-", str(tmp)])
    os.replace(tmp, dest)


def cmux_cli() -> str:
    return os.environ.get("CMUX_CLI") or shutil.which("cmux") or "cmux"


def browser_tabs() -> list[str]:
    out = run([cmux_cli(), "browser", "page", "tabs", "--all", "--json"], timeout=15).stdout
    data = json.loads(out or b"{}")
    tabs = data.get("tabs") if isinstance(data, dict) else data
    return [str(tab["id"]) for tab in tabs or [] if tab.get("id")]


def runs_on_chromium(tab: str) -> bool:
    """A tab's engine, asked of its page: CEF's user agent says Chrome/, WebKit's does not.

    The tab list carries no engine, so this asks each page while its renderer still runs. A tab
    that does not answer (never loaded, or its renderer already gone) counts as not Chromium: it is
    left alone, and a CEF one shows its own Reload button.
    """
    try:
        proc = run([cmux_cli(), "browser", tab, "eval", "navigator.userAgent"], check=False,
                   timeout=5)
    except subprocess.TimeoutExpired:
        return False
    return proc.returncode == 0 and b"Chrome/" in proc.stdout


def chromium_tabs() -> list[str]:
    tabs = browser_tabs()
    with ThreadPoolExecutor(max_workers=8) as pool:
        engines = list(pool.map(runs_on_chromium, tabs))
    return [tab for tab, chromium in zip(tabs, engines) if chromium]


def respawn(app: Path, gpu: bool = False) -> dict:
    if sys.platform == "linux" and run is _DEFAULT_RUN and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        procs = _linux_ps_table()
    else:
        procs = parse_ps(run(["ps", "-axww", "-o", "pid=,ppid=,args="], timeout=10).stdout.decode(errors="replace"))
    app_pid = app_process(app, procs)
    tabs = chromium_tabs()  # before the renderers end, while every page can still answer
    ended = helpers_to_end(procs, app_pid, gpu)
    for pid in ended:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    reloaded, failed = 0, []
    for tab in tabs:
        if run([cmux_cli(), "browser", tab, "reload"], check=False, timeout=15).returncode == 0:
            reloaded += 1
        else:
            failed.append(tab)
    return {"app_pid": app_pid, "ended": ended, "reloaded": reloaded, "reload_failed": failed}


def swap(app: Path, built: Path, gpu: bool = False) -> dict:
    t0 = time.monotonic()
    swap_in(built, framework_binary(app))
    t1 = time.monotonic()
    result = respawn(app, gpu)
    t2 = time.monotonic()
    result["seconds"] = {"swap": round(t1 - t0, 3), "respawn": round(t2 - t1, 3)}
    return result


# --- the build host -------------------------------------------------------------------------------

BUILD_SCRIPT = r"""
set -euo pipefail
src="$1"; out="$2"; target="$3"; keep="$4"
mkdir -p "$keep/orig"
cd "$src"
case "$out" in out/*) ;; *) echo "out dir must be out/<name>" >&2; exit 64;; esac
bin="$out/$BINARY"
before=$(stat -f '%m %z %i' "$bin" 2>/dev/null || stat -c '%Y %s %i' "$bin" 2>/dev/null || echo none)
t0=$(date +%s)
set +e
autoninja -C "$out" "$target" < /dev/null > "$keep/build.log" 2>&1
rc=$?
set -e
t1=$(date +%s)
after=$(stat -f '%m %z %i' "$bin" 2>/dev/null || stat -c '%Y %s %i' "$bin" 2>/dev/null || echo none)
sha=""
if [ "$rc" = 0 ] && [ "$before" != "$after" ]; then
  sha=$(shasum -a 256 "$bin" 2>/dev/null | cut -c1-64 || sha256sum "$bin" | cut -c1-64)
  ln -sfn "$PWD/$bin" "$keep/framework"  # the framework's path has spaces; rsync fetches this link
fi
printf '{"rc": %d, "build_seconds": %d, "binary": "%s", "sha256": "%s"}\n' "$rc" $((t1 - t0)) "$bin" "$sha"
"""

KEEP_SCRIPT = r"""
set -euo pipefail
src="$1"; keep="$2"; shift 2
mkdir -p "$keep/orig"
cd "$src"
# The tree's own copy of each path, kept once and before the edit lands, so stop can put it back.
for rel in "$@"; do
  case "$rel" in /*|*..*) echo "refusing $rel" >&2; exit 64;; esac
  # A path the tree did not have is marked under absent/, apart from orig/, so no real name can collide.
  if [ ! -e "$keep/orig/$rel" ] && [ ! -e "$keep/absent/$rel" ]; then
    if [ -e "$rel" ]; then
      mkdir -p "$(dirname "$keep/orig/$rel")"; cp -p "$rel" "$keep/orig/$rel"
    else
      mkdir -p "$(dirname "$keep/absent/$rel")"; : > "$keep/absent/$rel"
    fi
  fi
done
"""

RESTORE_SCRIPT = r"""
set -euo pipefail
src="$1"; keep="$2"; shift 2
[ -d "$keep/orig" ] || [ -d "$keep/absent" ] || { echo 0; exit 0; }
cd "$src"
n=0
put_back() {  # $1: a kept file under $keep/orig, or a marker under $keep/absent
  case "$1" in
    "$keep/absent/"*) rm -f "${1#$keep/absent/}" ;;
    *) local rel="${1#$keep/orig/}"; mkdir -p "$(dirname "$rel")"; cp "$1" "$rel" ;;
  esac
  rm -f "$1"
  n=$((n + 1))
}
if [ "$#" -gt 0 ]; then  # only these paths (edits deleted while watching); the rest stay kept
  for rel in "$@"; do
    case "$rel" in /*|*..*) echo "refusing $rel" >&2; exit 64;; esac
    for f in "$keep/orig/$rel" "$keep/absent/$rel"; do if [ -e "$f" ]; then put_back "$f"; fi; done
  done
else
  while IFS= read -r -d '' f; do put_back "$f"; done < <(find "$keep/orig" "$keep/absent" -type f -print0 2>/dev/null)
  rm -rf "$keep"
fi
echo "$n"
"""


class Builder:
    def __init__(self, cfg: dict, state: Path):
        self.host = cfg["build_host"]
        self.out = cfg["out"]
        self.target = cfg["target"]
        self.binary_rel = cfg.get("binary_rel", BUILT_BINARY_REL)
        self._src = cfg["src"]
        self._keep = f"~/.cmux-chromium-live/{cfg['session']}"
        self._home: str | None = None
        self.state = state

    def absolute(self, path: str) -> str:
        """A build-host path with a leading ~ made absolute, so nothing is expanded by a shell."""
        if path != "~" and not path.startswith("~/"):
            return path
        if self._home is None:
            self._home = run(self.ssh() + ['printf %s "$HOME"']).stdout.decode().strip()
            if not self._home.startswith("/"):
                raise LiveError(f"{self.host}: could not read its home folder")
        return self._home + path[1:]

    @property
    def src(self) -> str:
        return self.absolute(self._src)

    @property
    def keep(self) -> str:
        return self.absolute(self._keep)

    def ssh(self) -> list[str]:
        control = self.state / "ssh-%C"
        return ["ssh", "-o", "BatchMode=yes", "-o", "ControlMaster=auto",
                "-o", f"ControlPath={control}", "-o", "ControlPersist=900", self.host]

    def remote(self, script: str, *args: str) -> str:
        """Run script on the build host; every argument reaches it as one quoted word."""
        cmd = "bash -s -- " + " ".join(shlex.quote(a) for a in args)
        return run(self.ssh() + [cmd], input=script.encode()).stdout.decode(errors="replace")

    def rsync_remote(self, path: str) -> str:
        """HOST:PATH for rsync. rsync 3.2.4+ protects remote arguments and older ones split them in the
        remote shell, so no quoting is right for both: PATH must need none."""
        if shlex.quote(path) != path:
            raise LiveError(f"{path!r} on {self.host} has a space or shell character rsync cannot carry")
        return f"{self.host}:{path}"

    def sync(self, edits: Path, rels: list[str]) -> None:
        if not rels:
            return
        listing = "\n".join(rels) + "\n"
        self.remote(KEEP_SCRIPT, self.src, self.keep, *rels)
        files_from = self.state / "sync.list"
        files_from.write_text(listing)
        rsh = shlex.join(self.ssh()[:-1])
        run(["rsync", "-a", "-z", "--files-from", str(files_from), "-e", rsh,
             str(edits) + "/", self.rsync_remote(self.src + "/")])

    def build(self) -> dict:
        script = f"BINARY={shlex.quote(self.binary_rel)}\n" + BUILD_SCRIPT
        text = self.remote(script, self.src, self.out, self.target, self.keep)
        line = [l for l in text.splitlines() if l.startswith("{")][-1]
        return json.loads(line)

    def fetch(self, report: dict, generation: Path) -> Path:
        generation.mkdir(parents=True, exist_ok=True)
        dest = generation / BINARY_NAME
        previous = sorted(p for p in generation.parent.iterdir() if p != generation and
                          (p / BINARY_NAME).is_file())
        if previous:
            shutil.copy2(previous[-1] / BINARY_NAME, dest)  # rsync sends only the delta
        rsh = shlex.join(self.ssh()[:-1])
        # -L: the build's link to the framework (its own path has spaces) comes back as the file.
        # No -z: the delta is a few hundred KB, but compression still runs over every matched byte. A
        # client that falls back to zlib (macOS rsync 2.6.9, openrsync) spent 21.8 s on 460 MB, against 0.77 s.
        run(["rsync", "-a", "-L", "--inplace", "-e", rsh,
             self.rsync_remote(self.keep + "/framework"), str(dest)])
        if sha256(dest) != report["sha256"]:
            raise LiveError("the fetched framework does not match the build host's sha256")
        for old in previous:  # only the newest build is kept, as the next fetch's delta base
            shutil.rmtree(old, ignore_errors=True)
        return dest

    def restore(self, rels: list[str] | None = None) -> int:
        """Put back the tree's own copy of RELS (every kept path when None), and forget those paths."""
        return int(self.remote(RESTORE_SCRIPT, self.src, self.keep, *(rels or [])).strip() or 0)


def sha256(path: Path) -> str:
    with path.open("rb") as fh:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(fh, "sha256").hexdigest()
        h = hashlib.sha256()
        for block in iter(lambda: fh.read(1 << 20), b""):
            h.update(block)
        return h.hexdigest()


def scan(root: Path) -> dict[str, int]:
    seen: dict[str, int] = {}
    if not root.is_dir():
        return seen
    stack = [(os.fspath(root), "")]
    while stack:
        cur, rel_prefix = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, f"{rel_prefix}{name}/"))
                        elif not name.startswith(".") and entry.is_file(follow_symlinks=True):
                            seen[f"{rel_prefix}{name}"] = entry.stat(follow_symlinks=True).st_mtime_ns
                    except OSError:
                        pass
        except OSError:
            pass
    return seen


def record(state: Path, entry: dict) -> None:
    state.mkdir(parents=True, exist_ok=True)
    (state / "last.json").write_text(json.dumps(entry, indent=2) + "\n")
    with (state / "history.jsonl").open("a") as fh:
        fh.write(json.dumps(entry) + "\n")


def cycle(cfg: dict, state: Path, builder: Builder, rels: list[str], saved_at: float) -> dict:
    edits, app = Path(cfg["edits"]), Path(cfg["app"])
    t = {}
    t0 = time.monotonic()
    builder.sync(edits, rels)
    t["sync"] = time.monotonic() - t0
    t1 = time.monotonic()
    report = builder.build()
    t["build"] = time.monotonic() - t1
    entry = {"at": time.time(), "files": rels, "build": report}
    if report["rc"] != 0:
        entry["error"] = "build failed (see the build host's build.log)"
    elif not report["sha256"]:
        entry["note"] = "the framework did not change (nothing to swap)"
    else:
        t2 = time.monotonic()
        built = builder.fetch(report, state / "builds" / time.strftime("%Y%m%dT%H%M%S"))
        t["fetch"] = time.monotonic() - t2
        result = swap(app, built, cfg.get("gpu", False))
        t.update(result.pop("seconds"))
        entry["respawn"] = result
        live_frames.built("chromium", tree=cfg.get("tree"))  # the pages reloaded on the new engine: the chat's frame shows it
    t["save_to_reloaded"] = time.time() - saved_at
    entry["seconds"] = {k: round(v, 3) for k, v in t.items()}
    record(state, entry)
    return entry


@contextmanager
def exclusive(state: Path):
    """Held by `start` until the watcher's pid is written and by `stop` throughout, so a stop never sees a
    config without its pid and two starts never both find no watcher."""
    state.mkdir(parents=True, exist_ok=True)
    with (state / "lock").open("a") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fh, fcntl.LOCK_UN)


def pid_file(state: Path) -> Path:
    return state / "watch.pid"


def is_watcher(pid: int) -> bool:
    """Whether PID is still this tool's watcher: a recorded pid can be reused by an unrelated process."""
    if sys.platform == "linux" and run is _DEFAULT_RUN and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        out = _linux_pid_args(pid)
    else:
        out = run(["ps", "-ww", "-o", "args=", "-p", str(pid)], check=False, timeout=10).stdout.decode(errors="replace")
    return "chromium-live.py" in out and ("_watch" in out or "--foreground" in out)


def running_pid(state: Path) -> int | None:
    try:
        pid = int(pid_file(state).read_text().split()[0])
        os.kill(pid, 0)
    except (OSError, ValueError, IndexError):
        pid = None
    if pid is not None and is_watcher(pid):
        return pid
    pid_file(state).unlink(missing_ok=True)  # stale: the watcher is gone, or its pid now belongs to another process
    return None


def watch(cfg: dict, state: Path) -> int:
    builder = Builder(cfg, state)
    edits = Path(cfg["edits"])
    stop = state / "stop"  # cleared by `start` before this watcher began, so a stop sent meanwhile is kept
    last = scan(edits)
    log(f"watching {edits} (builds {cfg['target']} on {cfg['build_host']})")
    while not stop.exists():  # stop condition: `chromium-live.py stop`
        time.sleep(SCAN_INTERVAL_S)
        cur = scan(edits)
        rels = sorted(r for r, m in cur.items() if last.get(r) != m)
        removed = sorted(r for r in last if r not in cur)
        last = cur
        if rels or removed:
            saved_at = max([cur[r] for r in rels], default=time.time_ns()) / 1e9
            try:
                if removed:  # an edit deleted here: the build host's tree gets its own copy back
                    builder.restore(removed)
                entry = cycle(cfg, state, builder, rels, saved_at)
                log(summary(entry))
            except (LiveError, subprocess.SubprocessError, OSError) as err:
                record(state, {"at": time.time(), "files": rels, "error": str(err)})
                log(str(err))
    stop.unlink(missing_ok=True)
    return 0


def summary(entry: dict) -> str:
    if entry.get("error"):
        return f"{', '.join(entry.get('files', []))}: {entry['error']}"
    s = entry.get("seconds", {})
    if entry.get("note"):
        return f"{entry['note']} (build {s.get('build', 0):.1f} s)"
    r = entry.get("respawn", {})
    return (f"swapped; {len(r.get('ended', []))} renderers ended, {r.get('reloaded', 0)} pages "
            f"reloaded; save to reloaded {s.get('save_to_reloaded', 0):.1f} s "
            f"(build {s.get('build', 0):.1f}, fetch {s.get('fetch', 0):.1f}, "
            f"swap {s.get('swap', 0):.2f}, respawn {s.get('respawn', 0):.2f})")


def checkout(worktree: str | None) -> Path:
    if worktree:
        return Path(worktree).resolve()
    out = run(["git", "rev-parse", "--show-toplevel"], check=False)
    if out.returncode != 0:
        raise LiveError("not in a cmux checkout; pass --worktree")
    return Path(out.stdout.decode().strip())


def command_start(args) -> int:
    state = state_dir()
    with exclusive(state):
        cfg = start_locked(args, state)
    if args.foreground:
        try:
            return watch(cfg, state)
        finally:
            pid_file(state).unlink(missing_ok=True)
    print(f"Watching {cfg['edits']}: a saved file under it lands at chromium/src/<same path> on "
          f"{args.build_host} and builds {args.target}; open Chromium pages reload on the build. "
          f"`cmux live status` shows the last swap.")
    return 0


def start_locked(args, state: Path) -> dict:
    """Write the config and the watcher's pid together (the caller holds the lock); returns the config."""
    if running_pid(state):
        raise LiveError("already watching; `chromium-live.py stop` first")
    stale = state / "config.json"
    if stale.is_file():  # a watcher that died without `stop`: its kept copies go back before a new session
        n = Builder(json.loads(stale.read_text()), state).restore()
        log(f"put back {n} file(s) an earlier session left in the build host's tree")
        stale.unlink()
    tree = checkout(args.worktree)
    app = Path(args.app).resolve() if args.app else running_app()
    framework_binary(app)
    edits = Path(args.edits).resolve() if args.edits else tree / ".cmux-dev/chromium"
    edits.mkdir(parents=True, exist_ok=True)
    cfg = {"build_host": args.build_host, "src": args.src, "out": args.out, "target": args.target,
           "binary_rel": args.binary_rel, "edits": str(edits), "app": str(app), "gpu": args.gpu,
           "tree": str(tree),
           "session": hashlib.sha256(f"{tree}:{time.time()}".encode()).hexdigest()[:12]}
    (state / "config.json").write_text(json.dumps(cfg, indent=2) + "\n")
    (state / "stop").unlink(missing_ok=True)
    if args.foreground:
        pid_file(state).write_text(f"{os.getpid()} {tree}\n")
        return cfg
    with (state / "watch.log").open("a") as logf:
        proc = subprocess.Popen([sys.executable, __file__, "_watch"], stdout=logf, stderr=logf,
                                stdin=subprocess.DEVNULL, start_new_session=True)
    pid_file(state).write_text(f"{proc.pid} {tree}\n")
    return cfg


def command_stop(_args) -> int:
    state = state_dir()
    with exclusive(state):
        return stop_locked(state)


def stop_locked(state: Path) -> int:
    pid = running_pid(state)
    if pid:
        (state / "stop").write_text("stop\n")
        # Restore only once the watcher is gone, so a cycle in flight cannot send its edit after.
        deadline = time.monotonic() + STOP_WAIT_S
        while running_pid(state) == pid and time.monotonic() < deadline:
            time.sleep(0.2)
        if running_pid(state) == pid:
            os.kill(pid, signal.SIGTERM)  # our own watcher, started by `start`
            # It exits on SIGTERM: wait until its pid is gone before restoring.
            gone_by = time.monotonic() + 10
            while running_pid(state) == pid and time.monotonic() < gone_by:
                time.sleep(0.1)
            if running_pid(state) == pid:
                safe_print(f"note: the watcher {pid} still runs 10 s after SIGTERM; restoring anyway")
    cfg_path = state / "config.json"
    if cfg_path.is_file():
        cfg = json.loads(cfg_path.read_text())
        n = Builder(cfg, state).restore()
        safe_print(f"Stopped. Put back {n} file(s) in the build host's tree; the app keeps the last build "
                   "until it restarts.")
        cfg_path.unlink()
    else:
        safe_print("Not watching.")
    return 0


def command_status(args) -> int:
    state = state_dir()
    last = state / "last.json"
    if args.if_used and not last.is_file():
        return 0
    entry = json.loads(last.read_text()) if last.is_file() else None
    watching = running_pid(state) is not None
    if args.json:
        print(json.dumps({"watching": watching, "last": entry}))
        return 0
    print(f"Chromium live: {'watching' if watching else 'not watching'}")
    if entry:
        when = time.strftime("%H:%M:%SZ", time.gmtime(entry["at"]))
        print(f"  last {when}: {summary(entry)}")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    st = sub.add_parser("start")
    st.add_argument("--build-host", required=True, help="ssh target holding a warm engine tree")
    st.add_argument("--src", required=True, help="chromium/src on the build host")
    st.add_argument("--out", default=DEFAULT_OUT)
    st.add_argument("--target", default=DEFAULT_TARGET)
    st.add_argument("--binary-rel", default=BUILT_BINARY_REL,
                    help="the framework binary below OUT that the target links")
    st.add_argument("--edits")
    st.add_argument("--app")
    st.add_argument("--worktree")
    st.add_argument("--gpu", action="store_true")
    st.add_argument("--foreground", action="store_true")
    sw = sub.add_parser("swap")
    sw.add_argument("binary", type=Path)
    sw.add_argument("--app")
    sw.add_argument("--gpu", action="store_true")
    rs = sub.add_parser("respawn")
    rs.add_argument("--app")
    rs.add_argument("--gpu", action="store_true")
    sub.add_parser("stop")
    stt = sub.add_parser("status")
    stt.add_argument("--json", action="store_true")
    stt.add_argument("--if-used", action="store_true")
    sub.add_parser("_watch")
    args = parser.parse_args(argv)
    try:
        if args.cmd == "start":
            return command_start(args)
        if args.cmd == "stop":
            return command_stop(args)
        if args.cmd == "status":
            return command_status(args)
        if args.cmd == "_watch":
            state = state_dir()
            return watch(json.loads((state / "config.json").read_text()), state)
        app = Path(args.app).resolve() if args.app else running_app()
        if args.cmd == "swap":
            result = swap(app, args.binary.resolve(), args.gpu)
        else:
            result = respawn(app, args.gpu)
        record(state_dir(), {"at": time.time(), "files": [], "respawn": result,
                             "seconds": result.get("seconds", {})})
        print(json.dumps(result))
        return 0
    except LiveError as err:
        log(str(err))
        return 1


if __name__ == "__main__":
    sys.exit(main())
