#!/usr/bin/env python3
"""The degenerate lab: Leo's god chats, restarts, streaming, connectivity storms and load, small
against god in one harness, idle against loaded, and whether every number comes back once the
load is lifted.

Leo, 2026-11-12: "are you guys able to simulate my god-chats? like a true gb-level history sample
and stuff, and also simulate restarts? and simulate fps under load for stuff? and simulate
streaming text and acpmux along with lots of connectivity? like truly degenerated cases/states and
seeing where we can identify more perf to tackle". The goal: "even if a chat is long, there should
be no percievable difference" (cmuxterm-hq#9776).

Parts (each a subcommand; `matrix` runs them all):

- `fixtures`: seeded transcripts at each --scale (gen_transcript.py: Claude Code and Codex, the
  coordinator's measured line types, sizes and blocks).
- `daemon`: the real acpmux daemon over a small and a god home (acpmux `tests/god_daemon.rs`, lane
  W0's fixture: 527 chats, the god chat's 1 GB log and JSONL, 26+ peers of 400 rows): startup to
  first list frame, peers listed, attach, send to first token, reconnect, RSS, and the daemon's
  own gauges. --churn SECS adds fleet load (every peer link cut every --flap seconds, --streams
  chats streaming, an app connection that reconnects its list watch) and samples RSS over time.
- `chat`: one god chat restarted, opened and streamed into with 32 watchers, one stalled (acpmux
  `stress::god_chat`, W0): bytes read and milliseconds, small against god.
- `webview`: the agent chat pane on the Linux web UI (webviews/bench/degenerate-chat-frames.bench.ts):
  frame intervals, long tasks and FPS for cold open, scroll, fling and streaming at --tps.

Each runs under a --load: `idle`, `cpu` (load average --cpu-load, 100 by default: stress-ng when it
is installed, else burner processes this script owns), or `mem` (memory pressure: a hog that holds
all but --mem-headroom of the machine's available memory, into swap where there is swap). A loaded
run is followed by the same run with the load lifted, `recovered`, so a number that stays bad after
the load is gone shows.

--profile: `perf record` of the daemon while it runs, when perf can (kernel.perf_event_paranoid
at most 1, or root), and the webview bench's Chrome trace; dhat heap sites with --heap.

Output under --out: one JSON per run, `results.json` (every run), `god-small.json` (the rows the
nightly report's `--god-small` reads: {"rows": [{"name", "small_p95", "god_p95"}]}), and
`summary.md`.

    lab.py matrix --out /tmp/lab [--preset nightly|full] [--profile]
    lab.py daemon --scale 0.1 --load cpu --churn 600 --out /tmp/lab
    lab.py plan --preset nightly                  # the CI matrix: one job per part, scale and load
    lab.py merge --out /tmp/lab /tmp/jobs/*       # every job's results.json into one run's outputs
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
TUI = ROOT / "cmux-tui"
WEBVIEWS = ROOT / "webviews"

PRESETS = {
    # The nightly: every part at 0.1x and 1x, idle and loaded; one CI job per part, scale and load (`plan`).
    "nightly": {"scales": [0.1, 1.0], "loads": ["idle", "cpu", "mem"], "churn": 300, "tps": "50,500"},
    # The slope: 0.1x, 1x and 3x (3x writes about 7 GB of fixtures).
    "full": {"scales": [0.1, 1.0, 3.0], "loads": ["idle", "cpu", "mem"], "churn": 900, "tps": "50,500"},
    # A check that the harness runs, in minutes.
    "smoke": {"scales": [0.02], "loads": ["idle"], "churn": 30, "tps": "50"},
}


def log(msg: str) -> None:
    print(f"[lab {time.strftime('%H:%M:%S')}] {msg}", file=sys.stderr, flush=True)


# --- loads -------------------------------------------------------------------------------------


# The cpu load runs as a background build does, at the lowest priority: every CPU stays busy and the load
# average reaches --cpu-load, but a waiting daemon thread runs first. At nice 0 the 100 workers took about
# 11/12 of every CPU (the runner's systemd cgroup turns autogroup off), and the restart a person waits on
# took 6.2 s against 0.27 s recovered: the lab measured the CPU share, not the daemon.
LOAD_NICE = 19


class Load:
    """A load this script starts and stops by its own process group, never by name."""

    def __init__(self, kind: str, cpu_load: int, mem_headroom_mb: int):
        self.kind = kind
        self.cpu_load = cpu_load
        self.mem_headroom_mb = mem_headroom_mb
        self.procs: list[subprocess.Popen] = []
        self.detail: dict = {"kind": kind}

    def start(self) -> None:
        if self.kind == "cpu":
            if shutil.which("stress-ng"):
                cmd = ["nice", "-n", str(LOAD_NICE), "stress-ng", "--cpu", str(self.cpu_load), "--cpu-load", "100", "--timeout", "0"]
                self.detail["tool"] = "stress-ng"
            else:
                burner = f"import os\nos.nice({LOAD_NICE})\nwhile True: pass\n"
                cmd = None
                for _ in range(self.cpu_load):
                    self.procs.append(subprocess.Popen([sys.executable, "-I", "-c", burner], start_new_session=True))
                self.detail["tool"] = f"{self.cpu_load} burner processes"
            if cmd:
                self.procs.append(subprocess.Popen(cmd, start_new_session=True, stdout=subprocess.DEVNULL))
        elif self.kind == "mem":
            avail = meminfo("MemAvailable")
            swap = meminfo("SwapTotal")
            hold = max(0, avail - self.mem_headroom_mb * 1024 * 1024)
            # The hog touches every page it holds, then sleeps holding them. It asks to be the kernel's first
            # OOM victim: a bench that outgrows the headroom (Chrome in the webview part) then loses the hog,
            # not the CI runner's worker, whose kill ends the job as "the runner has received a shutdown signal"
            # with no row and no panic.
            hog = (
                "import sys,time\ntry: open('/proc/self/oom_score_adj','w').write('1000')\nexcept OSError: pass\n"
                "n=int(sys.argv[1])\nchunks=[]\nstep=64<<20\n"
                "while n>0:\n b=bytearray(min(step,n))\n for i in range(0,len(b),4096): b[i]=1\n"
                " chunks.append(b); n-=len(b)\nprint('held',flush=True)\nwhile True: time.sleep(60)\n"
            )
            scope = hog_scope()
            p = subprocess.Popen(scope + [sys.executable, "-I", "-c", hog, str(hold)], start_new_session=True,
                                 stdout=subprocess.PIPE, text=True)
            p.stdout.readline()
            self.procs.append(p)
            self.detail.update({"heldBytes": hold, "availableBefore": avail, "swapTotal": swap, "ownScope": bool(scope)})
        if self.kind == "cpu":
            self.detail["nice"] = LOAD_NICE
        if self.procs and self.kind == "cpu":
            # The load reaches its level: the machine's CPUs are as busy as the load asks (the mem hog said
            # "held" above once it held its pages).
            want = 0.8 * min(self.cpu_load, os.cpu_count() or 1) / (os.cpu_count() or 1)
            deadline = time.monotonic() + 30
            busy = cpu_busy(0.25)
            while busy < want and time.monotonic() < deadline:
                busy = cpu_busy(0.25)
            if busy < want:
                log(f"cpu load: CPUs {busy:.0%} busy after 30 s, under the {want:.0%} the load asks")
            self.detail["cpuBusyAtStart"] = round(busy, 3)
        self.detail["loadavg1"] = os.getloadavg()[0]

    def stop(self) -> None:
        if self.kind == "mem" and self.procs and self.procs[0].poll() is not None:
            # The kernel took the hog (above): the bench outgrew the headroom and ran the rest unpressed.
            self.detail["hogOomKilled"] = True
        for p in self.procs:
            try:
                # In its own scope the hog's group also holds sudo (root): the kill reaches the hog, sudo then exits.
                os.killpg(p.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            p.wait()
        self.procs.clear()


def hog_scope() -> list[str]:
    """The command prefix that puts the mem hog in a systemd scope of its own, or [] where it cannot.

    The kernel's OOM kill of the hog (oom_score_adj 1000, Load.start) counts against the cgroup it sits in. On a JIT
    runner VM that is cmux-gha-runner.service, at systemd's default OOMPolicy=stop, so the hog's kill stopped the whole
    runner: every `mem` cell that outgrew the headroom (daemon-x0.1-mem, daemon-x1-mem, webview-x0.1-mem in runs
    46338597157 and 46536891430) ended "The runner has received a shutdown signal" with no row, and the plan job
    carried that red to every nightly-next push of the day. In a scope of its own, at OOMPolicy=continue, the kill
    takes the hog and nothing else. The hog keeps the runner's uid; the runner may sudo (runner-startup.sh)."""
    if not sys.platform.startswith("linux") or not shutil.which("systemd-run") or not shutil.which("sudo"):
        return []
    if not Path("/run/systemd/system").is_dir():
        return []
    if subprocess.run(["sudo", "-n", "true"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0:
        return []
    return ["sudo", "-n", "systemd-run", "--scope", "--quiet", "--collect", "-p", "OOMPolicy=continue",
            f"--uid={os.getuid()}", f"--gid={os.getgid()}", "--"]


def cpu_busy(window: float) -> float:
    """The fraction of all CPUs' time that was busy over `window` seconds (/proc/stat)."""
    def sample() -> tuple[int, int]:
        fields = [int(x) for x in Path("/proc/stat").read_text().splitlines()[0].split()[1:]]
        idle = fields[3] + (fields[4] if len(fields) > 4 else 0)
        return sum(fields), idle
    total0, idle0 = sample()
    time.sleep(window)  # sleep-ok: the sampling window of the CPU busy fraction
    total1, idle1 = sample()
    return 1 - (idle1 - idle0) / max(1, total1 - total0)


def meminfo(field: str) -> int:
    for line in Path("/proc/meminfo").read_text().splitlines():
        if line.startswith(field + ":"):
            return int(line.split()[1]) * 1024
    return 0


# --- parts -------------------------------------------------------------------------------------


def run_logged(cmd: list[str], env: dict, cwd: Path, out: Path, timeout: int) -> tuple[int, str]:
    """Runs `cmd`, its output to `out` and back as text; the exit code, or 124 past `timeout`."""
    log("run: " + " ".join(cmd))
    with out.open("w") as f:
        p = subprocess.Popen(cmd, env=env, cwd=cwd, stdout=f, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            code = p.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)
            p.wait()
            code = 124
    return code, out.read_text(errors="replace")


# How much of a failed run's log its result carries: the panic and the lines before the exit.
FAIL_TAIL = 30
PANIC = re.compile(r"panicked at|^thread '|assertion|^failures:|^---- |FAILED|error(\[E\d+\])?:")
DIED = re.compile(r"(process didn't exit successfully): `(\S+).*?`\s*(\((?:signal|exit status)[^)]*\))\s*$")


def failure_lines(code: int, text: str) -> list[str]:
    """A failed run's cause, from its log: every panic and assertion line, then the log's last lines.
    The log itself is an artifact uploaded at the end of the job, which a runner shut down
    mid-job never reaches; these go into the job's own log as `LAB-FAIL` lines."""
    if code == 0:
        return []
    lines = text.splitlines()
    picked = []
    for i, line in enumerate(lines):
        if PANIC.search(line) and line not in picked:
            picked.append(line)
        # A panic's message is the line after "panicked at": it holds the numbers (restart_ms,
        # split) the other patterns never match (run 47244232091, daemon-x1-idle).
        if "panicked at" in line and i + 1 < len(lines) and lines[i + 1] not in picked:
            picked.append(lines[i + 1])
    picked = picked[:40]
    tail = [line for line in lines[-FAIL_TAIL:] if line not in picked]
    # cargo's "process didn't exit successfully: `rustc ...` (signal: 9, SIGKILL: kill)" is a
    # several-KiB line whose cause sits at its end, past LOG_LINE (runs 46145570589, 46148652685).
    died = [f"{m.group(1)}: {Path(m.group(2)).name} {m.group(3)}" for line in lines if (m := DIED.search(line))]
    return [f"exit {code}" + (" (timed out)" if code == 124 else ""), *died, *picked, *tail]


def cargo_env(args) -> dict:
    env = dict(os.environ)
    env.setdefault("CARGO_PROFILE_RELEASE_DEBUG", "line-tables-only")
    # The shipping profile's thin LTO over one codegen unit makes the acpmux lib (and its test
    # harness) one rustc whose peak outgrew a cmux-linux pool slot's MemoryMax: the kernel killed
    # it 8 min in, no compiler error, both legs, two runs in a row (46145570589, 46148652685; the
    # same build passed at 06:39Z, before the slots got a cap). The lab measures bytes, waits and
    # memory at scale, not codegen, so its build skips LTO and splits the crate.
    env.setdefault("CARGO_PROFILE_RELEASE_LTO", "off")
    env.setdefault("CARGO_PROFILE_RELEASE_CODEGEN_UNITS", "16")
    if args.target_dir:
        env["CARGO_TARGET_DIR"] = args.target_dir
    env["TMPDIR"] = str(private_tmp(Path(args.out)))
    return env


def ancestor_refused(path: Path) -> str | None:
    """Why acpmux's private store would refuse a state folder under `path`, by the rule of its
    `validate_private_state_ancestors` (config.rs): every ancestor is this user's or root's, and a
    writable one is sticky. None when it would take it."""
    uid = os.getuid()
    for p in [path, *path.parents, *path.resolve().parents]:
        st = p.lstat()
        if st.st_uid not in (uid, 0):
            return f"{p} is owned by uid {st.st_uid}, not {uid} or root"
        if p.is_dir() and st.st_mode & 0o022 and not st.st_mode & 0o1000:
            return f"{p} is a non-sticky writable folder"
    return None


def private_tmp(out: Path) -> Path:
    """A private TMPDIR the store takes. Under the run's out folder when its ancestors pass; a
    shared self-hosted runner puts the workspace under another user's home (runner28 in
    /home/runner/work), which the store refuses, so then a private folder in /tmp."""
    tmp = out / "tmp"
    tmp.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp.chmod(0o700)
    why = ancestor_refused(tmp)
    if why is None:
        return tmp
    import tempfile

    tmp = Path(tempfile.mkdtemp(prefix="degenerate-lab-", dir="/tmp"))
    print(f"[lab] TMPDIR {tmp}: {why}", file=sys.stderr, flush=True)
    return tmp


def missing(path: Path, what: str) -> str | None:
    """Why a part cannot run on this tree: its harness is not in it yet (lane W0's, cmux#41882, #41833)."""
    return None if path.exists() else f"{what} is not in this tree ({path.relative_to(ROOT)})"


# `cmux-tui/Cargo.toml` pins `codegen-units = 1` per package (`[profile.release.package.acpmux]`,
# cmux-tui-core, cmux-tui), and a package override beats `CARGO_PROFILE_RELEASE_CODEGEN_UNITS`:
# with the environment's 16 set, rustc still built the acpmux test library as one unit and the
# slot's MemoryMax killed it 8 min in (signal 9, chat-x0.02-idle, run 46174754908). A `--config`
# on the command line beats the manifest's package overrides, so these split those crates too.
SPLIT_PACKAGES = ("acpmux", "cmux-tui-core", "cmux-tui")


def split_units() -> list[str]:
    """`--config` arguments giving each of [`SPLIT_PACKAGES`] the lab build's 16 codegen units."""
    out = []
    for package in SPLIT_PACKAGES:
        out += ["--config", f'profile.release.package."{package}".codegen-units=16']
    return out


def cargo_test(args, part: str) -> list[str]:
    """The `cargo test` a cargo part runs, up to its harness arguments."""
    cargo = ["cargo", *split_units(), "test", "-p", "acpmux", "--release"]
    if part == "daemon":
        features = ["--features", "dhat-heap"] if args.heap else []
        return [*cargo, *features, "--test", "god_daemon"]
    return [*cargo, "--lib", "stress::god_chat"]


# --- the build, once per commit ------------------------------------------------------------------
# Every daemon and chat cell compiled the same acpmux release test build: about 19 of a smoke cell's ~33 min, twice
# a pull request run (one daemon, one chat cell) and 12 times a night. The workflow's `build` job runs `lab.py build
# --export DIR` once per run (one commit) and uploads DIR; each cell passes it as `--prebuilt DIR` and runs the
# test binaries as cargo would, with no cargo and no compile. The binaries hold absolute paths (CARGO_BIN_EXE_acpmux,
# CARGO_MANIFEST_DIR, CARGO_TARGET_TMPDIR), so a cell takes them only from a build at its own checkout path and
# commit; anything else (another path, a --heap build, a missing file) builds as before.
# Leo, 2026-11-28: "de facto, im asking for 99% fewer minutes of ci time, period."
PREBUILT_MANIFEST = "prebuilt.json"
CRATE = TUI / "crates/acpmux"
# What cargo test sets for a test binary it runs, beyond the build's own environment.
CRATE_ENV = {"CARGO_MANIFEST_DIR": str(CRATE), "CARGO_PKG_NAME": "acpmux", "CARGO_CRATE_NAME": "acpmux"}


def head_commit() -> str:
    try:
        return subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True,
                              check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return ""


def built_executables(args, part: str) -> list[str] | None:
    """The executables `part`'s test build made (its test binary first, then acpmux's bins), from cargo's own
    report of a build that is already fresh. None when cargo does not answer."""
    env = cargo_env(args)
    env.setdefault("CARGO_BUILD_JOBS", str(args.build_jobs))
    proc = subprocess.run([*cargo_test(args, part), "--no-run", "--message-format=json"], cwd=TUI, env=env,
                          capture_output=True, text=True)
    if proc.returncode != 0:
        return None
    tests, bins = [], []
    for line in proc.stdout.splitlines():
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        exe = msg.get("executable") if msg.get("reason") == "compiler-artifact" else None
        if not exe:
            continue
        if msg.get("profile", {}).get("test"):
            tests.append(exe)
        elif "bin" in (msg.get("target") or {}).get("kind", []):
            bins.append(exe)
    return tests[:1] + bins if len(tests) == 1 else None


def export_build(args, export: Path) -> str | None:
    """Copies the daemon and chat test binaries and acpmux's bins into `export`, keyed by this checkout's path and
    commit (prebuilt.json). The reason when it could not, else None."""
    parts: dict[str, list[str]] = {}
    for part in ("daemon", "chat"):
        exes = built_executables(args, part)
        if not exes:
            return f"cargo named no single {part} test binary"
        parts[part] = exes
    export.mkdir(parents=True, exist_ok=True)
    files = sorted({exe for exes in parts.values() for exe in exes})
    for exe in files:
        rel = Path(exe).resolve().relative_to(ROOT.resolve())
        dest = export / "files" / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(exe, dest)
    manifest = {"root": str(ROOT.resolve()), "commit": head_commit(),
                "parts": {part: [str(Path(e).resolve().relative_to(ROOT.resolve())) for e in exes]
                          for part, exes in parts.items()}}
    (export / PREBUILT_MANIFEST).write_text(json.dumps(manifest, indent=1))
    log(f"exported {len(files)} binaries to {export}")
    return None


def prebuilt_refused(args, prebuilt: Path) -> str | None:
    """Why the cells cannot run `prebuilt`'s binaries here, else None."""
    if args.heap:
        return "a --heap run needs the dhat-heap build"
    try:
        manifest = json.loads((prebuilt / PREBUILT_MANIFEST).read_text())
    except (OSError, ValueError) as e:
        return f"no build manifest ({e.__class__.__name__})"
    if manifest.get("root") != str(ROOT.resolve()):
        return f"built at {manifest.get('root')}, this checkout is {ROOT.resolve()}"
    commit = head_commit()
    if not commit or manifest.get("commit") != commit:
        return f"built from {manifest.get('commit') or '?'}, this checkout is {commit or '?'}"
    for part in ("daemon", "chat"):
        exes = (manifest.get("parts") or {}).get(part) or []
        if not exes:
            return f"no {part} binary in the build"
        for rel in exes:
            if not (prebuilt / "files" / rel).is_file():
                return f"{rel} is missing from the build"
    return None


def install_prebuilt(args, prebuilt: Path) -> dict | None:
    """Puts `prebuilt`'s binaries where they were built (their absolute paths are compiled in) and returns each
    part's test binary; None, with the reason logged, when the cell builds its own."""
    why = prebuilt_refused(args, prebuilt)
    if why:
        log(f"prebuilt build not used: {why}; building here")
        return None
    manifest = json.loads((prebuilt / PREBUILT_MANIFEST).read_text())
    for exes in manifest["parts"].values():
        for rel in exes:
            dest = ROOT / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(prebuilt / "files" / rel, dest)
            dest.chmod(0o755)
    target = Path(args.target_dir) if args.target_dir else TUI / "target"
    (target / "tmp").mkdir(parents=True, exist_ok=True)  # CARGO_TARGET_TMPDIR
    log(f"prebuilt build used: {prebuilt} ({manifest['commit'][:12]})")
    return {part: str(ROOT / exes[0]) for part, exes in manifest["parts"].items()}


def test_command(args, part: str, harness: list[str]) -> tuple[list[str], Path]:
    """The command and working folder that run `part`'s test with `harness`: its prebuilt binary run as cargo test
    runs it (from the package folder), else `cargo test`."""
    exe = (getattr(args, "prebuilt_bins", None) or {}).get(part)
    if exe:
        filters = [] if part == "daemon" else ["stress::god_chat"]
        return [exe, *filters, *harness], CRATE
    return [*cargo_test(args, part), "--", *harness], TUI


def test_env(args) -> dict:
    env = cargo_env(args)
    if getattr(args, "prebuilt_bins", None):
        env.update(CRATE_ENV)
    return env


def prebuild(args, part: str, out_root: Path) -> dict | None:
    """Builds `part`'s test binary before any load starts and outside its run's timeout. A cold
    release build of acpmux on a loaded runner took most of the hour `--timeout` gives one run, so
    the nightly's x1 jobs died at exit 124 still compiling, the god run never started. The run
    after this finds the build fresh (same command, same env) and its timeout times the test."""
    if part not in ("daemon", "chat") or (getattr(args, "prebuilt_bins", None) or {}).get(part):
        return None
    out = out_root / f"{part}-build"
    out.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    # Two jobs: rustc's codegen units and the lib/test crates take jobserver tokens, so this bounds
    # the build's peak under a pool slot's MemoryMax; with all cores the base-merged acpmux lib was
    # SIGKILLed mid-build on both legs (run 46180367461). Fingerprints ignore the job count, so the
    # timed run still finds this build fresh.
    env = cargo_env(args)
    env.setdefault("CARGO_BUILD_JOBS", str(args.build_jobs))
    code, text = run_logged([*cargo_test(args, part), "--no-run"], env, TUI, out / "build.log",
                            args.build_timeout)
    log(f"{part} build: exit {code} in {time.monotonic() - started:.0f}s")
    if code == 0:
        return None
    return {"part": part, "scale": 0, "load": "build", "exit": code, "failure": failure_lines(code, text)}


def daemon_command(args) -> list[str]:
    """The daemon part's benches, one at a time. Cargo's harness runs a binary's tests side by side,
    so the god restart gate (2 s) was timed beside chat_size_sweep writing 4 GB and two churn
    benches: nightly-next run 46312553805 read 4290 ms there (socket ready 507 ms against 7 ms on
    the same home's first start), while the sweep's own restart, the same path, read 220 ms. Each
    bench measures its own run, not its neighbours'."""
    return test_command(args, "daemon", ["--ignored", "--nocapture", "--test-threads=1"])[0]


def part_daemon(args, scale: float, load: str, out: Path) -> dict:
    why = missing(TUI / "crates/acpmux/tests/god_daemon.rs", "the daemon god bench")
    if why:
        return {"part": "daemon", "scale": scale, "load": load, "exit": 0, "skipped": why}
    env = test_env(args)
    env.update({"ACPMUX_GOD_SHAPES": "small,god", "ACPMUX_GOD_SCALE": str(min(scale, 1.0)),
                "ACPMUX_GOD_CHURN_SECS": str(args.churn), "ACPMUX_GOD_FLAP_SECS": str(args.flap),
                "ACPMUX_GOD_STREAMS": str(args.streams)})
    if args.heap:
        env["ACPMUX_GOD_DHAT"] = "1"
    perf = start_perf_watch(args, out) if args.profile else None
    code, text = run_logged(daemon_command(args), env, test_command(args, "daemon", [])[1], out / "daemon.log",
                            args.timeout)
    if perf:
        perf.stop()
    runs = [json.loads(m) for m in re.findall(r"^GOD-BASELINE (\{.*\})$", text, re.M)]
    ratio = re.findall(r"^GOD-RATIO (\{.*\})$", text, re.M)
    churn = [json.loads(m) for m in re.findall(r"^CHURN (\{.*\})$", text, re.M)]
    return {"part": "daemon", "scale": scale, "load": load, "exit": code, "runs": runs,
            "ratio": json.loads(ratio[-1]) if ratio else None, "churnSamples": churn,
            "perf": perf.detail if perf else None, "failure": failure_lines(code, text)}


def part_chat(args, scale: float, load: str, out: Path) -> dict:
    why = missing(TUI / "crates/acpmux/src/stress/god_chat.rs", "the god chat stress")
    if why:
        return {"part": "chat", "scale": scale, "load": load, "exit": 0, "skipped": why}
    env = test_env(args)
    env["ACPMUX_STRESS_GOD_MB"] = str(max(8, int(1024 * scale)))
    cmd, cwd = test_command(args, "chat", ["--ignored", "--nocapture"])
    code, text = run_logged(cmd, env, cwd, out / "chat.log", args.timeout)
    rows = [line for line in text.splitlines() if line.startswith("STRESS")]
    return {"part": "chat", "scale": scale, "load": load, "exit": code, "stress": rows,
            "failure": failure_lines(code, text)}


def part_webview(args, scale: float, load: str, out: Path) -> dict:
    report = out / "webview.json"
    bun = shutil.which("bun") or str(Path.home() / ".bun/bin/bun")
    cmd = [bun, "bench/degenerate-chat-frames.bench.ts", "--tps", args.tps, "--out", str(report)]
    if args.profile:
        cmd += ["--trace", str(out / "traces")]
    code, text = run_logged(cmd, dict(os.environ), WEBVIEWS, out / "webview.log", args.timeout)
    data = json.loads(report.read_text()) if report.exists() else None
    return {"part": "webview", "scale": scale, "load": load, "exit": code, "report": data,
            "failure": failure_lines(code, text)}


def part_fixtures(args, scale: float, out: Path) -> dict:
    made = {}
    for fmt in ("claude", "codex"):
        path = Path(args.fixtures) / f"{fmt}-{scale:g}.jsonl"
        if not path.exists():
            text = subprocess.run([sys.executable, "-I", str(HERE / "gen_transcript.py"), "--out", str(path), "--scale", str(scale),
                                   "--format", fmt], check=True, capture_output=True, text=True).stdout
            (out / f"{fmt}-{scale:g}.summary.json").write_text(text)
        made[fmt] = str(path)
    return {"part": "fixtures", "scale": scale, "files": made}


class PerfWatch:
    """`perf record` of every acpmux daemon this run starts, when the kernel lets this user."""

    def __init__(self, out: Path):
        self.out = out
        self.proc: subprocess.Popen | None = None
        self.detail: dict = {}

    def stop(self) -> None:
        if self.proc:
            os.killpg(self.proc.pid, signal.SIGINT)
            self.proc.wait()
            report = self.out / "perf-report.txt"
            with report.open("w") as f:
                subprocess.run(["perf", "report", "-i", str(self.out / "perf.data"), "--no-children", "--percent-limit", "0.5",
                                "--stdio", "--sort", "symbol,srcline"], stdout=f, stderr=subprocess.DEVNULL)
            self.detail["report"] = str(report)


def perf_allowed() -> str | None:
    if not shutil.which("perf"):
        return "perf is not installed"
    if os.geteuid() == 0:
        return None
    level = int(Path("/proc/sys/kernel/perf_event_paranoid").read_text().strip() or 4)
    return None if level <= 1 else f"kernel.perf_event_paranoid is {level}"


def start_perf_watch(args, out: Path) -> PerfWatch | None:
    w = PerfWatch(out)
    why = perf_allowed()
    if why:
        w.detail["skipped"] = why
        return w
    # System-wide with call graphs, filtered to the daemon in the report: the daemon is a child of
    # cargo's test process and starts after this does.
    w.proc = subprocess.Popen(["perf", "record", "-F", "199", "-g", "-a", "-o", str(out / "perf.data"), "--", "sleep", str(args.timeout)],
                              start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    w.detail["data"] = str(out / "perf.data")
    return w


# --- matrix ------------------------------------------------------------------------------------


def god_small_rows(results: list[dict]) -> list[dict]:
    """The rows the nightly report reads: god p95 against small p95, one harness, idle runs."""
    rows = []
    for r in results:
        if r["part"] == "daemon" and len(r.get("runs") or []) == 2:
            small, god = r["runs"]
            for key, path in (("first_list_ms", ("firstListMs",)), ("peers_listed_ms", ("peersMs",)),
                              ("attach_us", ("attachUs", "p95")), ("send_first_token_us", ("sendFirstTokenUs", "p95")),
                              ("rss_bytes", ("rss",))):
                s, g = dig(small, path), dig(god, path)
                if isinstance(s, (int, float)) and isinstance(g, (int, float)):
                    rows.append({"name": f"daemon.{key}.{r['load']}.x{r['scale']:g}", "small_p95": s, "god_p95": g})
        if r["part"] == "webview" and r.get("report"):
            for row in r["report"].get("rows", []):
                rows.append({**row, "name": f"{row['name']}.{r['load']}"})
    return rows


def dig(d, path):
    for k in path:
        if not isinstance(d, dict):
            return None
        d = d.get(k)
    return d


def summary_md(results: list[dict], rows: list[dict]) -> str:
    lines = ["# Degenerate lab", "", "| row | small p95 | god p95 | god/small |", "|---|---:|---:|---:|"]
    for r in rows:
        ratio = r["god_p95"] / r["small_p95"] if r["small_p95"] else (1.0 if not r["god_p95"] else float("inf"))
        flag = " **over 1.2x**" if ratio > 1.2 else ""
        lines.append(f"| {r['name']} | {r['small_p95']:,} | {r['god_p95']:,} | {ratio:.2f}{flag} |")
    lines += ["", "| part | scale | load | exit |", "|---|---:|---|---:|"]
    for r in results:
        lines.append(f"| {r['part']} | {r.get('scale', '')} | {r.get('load', '')} | {r.get('skipped') or r.get('exit', '')} |")
    return "\n".join(lines) + "\n"


def run_part(args, part: str, scale: float, load: str, out_root: Path) -> list[dict]:
    """`part` under `load`, then once more with the load lifted (`recovered`)."""
    phases = [load] if load == "idle" else [load, "recovered"]
    results = []
    held = Load(load, args.cpu_load, args.mem_headroom) if load != "idle" else None
    for phase in phases:
        out = out_root / f"{part}-x{scale:g}-{phase}"
        out.mkdir(parents=True, exist_ok=True)
        if held and phase == load:
            held.start()
        try:
            fn = {"daemon": part_daemon, "chat": part_chat, "webview": part_webview}[part]
            r = fn(args, scale, phase, out)
        finally:
            if held and phase == load:
                held.stop()
                r_load = dict(held.detail)
        if held and phase == load:
            r["loadDetail"] = r_load
        (out / "result.json").write_text(json.dumps(r, indent=1))
        print_result(r)
        results.append(r)
    return results


# A CI log cuts a line at 400 characters; the rows go out under that.
LOG_LINE = 380


def result_lines(r: dict) -> list[str]:
    """`r` as `LAB-RESULT` lines a log keeps whole: a run cut before its artifacts upload (a runner
    shut down mid-matrix, as every nightly to 2026-11-25 was) still leaves each finished phase's rows."""
    head = {k: r.get(k) for k in ("part", "scale", "load", "exit", "skipped") if r.get(k) is not None}
    rows = [*(r.get("runs") or []), *([r["ratio"]] if r.get("ratio") else []), *(r.get("churnSamples") or []),
            *(r.get("stress") or [])]
    if r.get("part") == "webview" and r.get("report"):
        rows.extend(r["report"].get("rows") or [])
    lines = []
    for row in rows or [{}]:
        text = json.dumps({**head, "row": row}, separators=(",", ":"))
        while len(text) > LOG_LINE:
            lines.append("LAB-RESULT+ " + text[:LOG_LINE])
            text = text[LOG_LINE:]
        lines.append("LAB-RESULT " + text)
    tag = f"LAB-FAIL {r.get('part')} x{r.get('scale', 0):g} {r.get('load')}: "
    for line in r.get("failure") or []:
        lines.append((tag + line)[:LOG_LINE])
    return lines


def print_result(r: dict) -> None:
    for line in result_lines(r):
        print(line, flush=True)


def plan(preset: dict) -> list[dict]:
    """The matrix as separate CI jobs, one per part, scale and load (a loaded run's `recovered`
    phase stays in its job). Run serially it was about four hours, and every nightly's one job was
    shut down before it ended (the 2026-11-25 23:18Z run was cut at 83 min, still at 0.1x)."""
    jobs = [{"part": "fixtures", "scale": s, "load": "idle"} for s in preset["scales"]]
    for part in ("daemon", "chat", "webview"):
        for scale in (preset["scales"] if part != "webview" else preset["scales"][:1]):
            jobs += [{"part": part, "scale": scale, "load": load} for load in preset["loads"]]
    for j in jobs:
        j["name"] = f"{j['part']}-x{j['scale']:g}-{j['load']}"
    return jobs


def merge(dirs: list[str], out_root: Path) -> list[dict]:
    """Every job's `results.json` under `dirs`, in plan order, as one run's."""
    results: list[dict] = []
    for d in dirs:
        for f in sorted(Path(d).rglob("results.json")):
            results.extend(json.loads(f.read_text()))
    order = {"fixtures": 0, "daemon": 1, "chat": 2, "webview": 3}
    results.sort(key=lambda r: (order.get(r.get("part"), 9), r.get("scale", 0)))
    return results


def write_outputs(results: list[dict], out_root: Path) -> None:
    rows = god_small_rows(results)
    (out_root / "results.json").write_text(json.dumps(results, indent=1))
    (out_root / "god-small.json").write_text(json.dumps({"rows": rows}, indent=1))
    (out_root / "summary.md").write_text(summary_md(results, rows))
    print((out_root / "summary.md").read_text())


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("command", choices=["matrix", "fixtures", "daemon", "chat", "webview", "plan", "merge", "build",
                                        "prebuilt-ok"])
    ap.add_argument("dirs", nargs="*", help="merge: folders holding each job's results.json")
    ap.add_argument("--out", help="output folder (every command but plan)")
    ap.add_argument("--preset", choices=sorted(PRESETS), default="nightly")
    ap.add_argument("--scale", type=float, action="append", help="scales (repeatable); default: the preset's")
    ap.add_argument("--load", action="append", choices=["idle", "cpu", "mem"], help="loads (repeatable); default: the preset's")
    ap.add_argument("--churn", type=int, help="seconds of fleet load in the daemon run")
    ap.add_argument("--flap", type=int, default=15, help="seconds between peer link cuts while churning")
    ap.add_argument("--streams", type=int, default=6, help="chats streaming while churning")
    ap.add_argument("--tps", help="webview streaming rates, tokens per second")
    ap.add_argument("--cpu-load", type=int, default=100)
    ap.add_argument("--mem-headroom", type=int, default=2048, help="MB the memory hog leaves available")
    ap.add_argument("--profile", action="store_true", help="perf record of the daemon, Chrome trace of the pane")
    ap.add_argument("--heap", action="store_true", help="dhat heap sites of the daemon (a dhat-heap build)")
    ap.add_argument("--fixtures", default=os.environ.get("DEGENERATE_LAB_FIXTURES", "/tmp/degenerate-lab-fixtures"))
    ap.add_argument("--target-dir", default=os.environ.get("CARGO_TARGET_DIR"))
    ap.add_argument("--timeout", type=int, default=3600, help="seconds any one run may take")
    ap.add_argument("--build-timeout", type=int, default=3600, help="seconds a part's test build may take")
    ap.add_argument("--build-jobs", type=int, default=2, help="cargo jobs a part's test build may use")
    ap.add_argument("--export", help="build: copy the daemon and chat test binaries here for the cells")
    ap.add_argument("--prebuilt", help="a `build --export` folder: run its binaries instead of building")
    args = ap.parse_intermixed_args()
    # acpmux refuses a state folder under a group- or world-writable one, and tempfile folders take the umask.
    os.umask(0o022)
    preset = PRESETS[args.preset]
    if args.command == "plan":
        print(json.dumps({"include": plan(preset)}, separators=(",", ":")))
        return 0
    if args.command == "prebuilt-ok":
        # The workflow's gate on the toolchain and R2 restore: a cell that runs the prebuilt binaries needs neither.
        why = prebuilt_refused(args, Path(args.prebuilt)) if args.prebuilt else "no --prebuilt"
        print("true" if why is None else "false")
        if why:
            log(f"prebuilt build not usable: {why}")
        return 0
    if not args.out:
        ap.error("--out is required")
    scales = args.scale or preset["scales"]
    loads = args.load or preset["loads"]
    args.churn = preset["churn"] if args.churn is None else args.churn
    args.tps = args.tps or preset["tps"]
    out_root = Path(args.out)
    out_root.mkdir(parents=True, exist_ok=True)
    if args.command == "merge":
        results = merge(args.dirs, out_root)
        write_outputs(results, out_root)
        for r in results:
            for line in result_lines(r):
                if line.startswith("LAB-FAIL"):
                    print(line)
        return 0 if results and all(r.get("exit", 0) == 0 for r in results) else 1
    if args.command == "build":
        # The daemon and chat parts' test builds and nothing run: cmux-next-degenerate-lab-seed.yml saves what this
        # builds to R2 (.github/actions/cargo-build-r2) and every lab run restores it, so its dependencies are not
        # compiled cold again. The same command and environment as prebuild, so the lab finds those units fresh.
        failed = [f for part in ("daemon", "chat") if (f := prebuild(args, part, out_root))]
        for f in failed:
            print_result(f)
        if not failed and args.export:
            # A failed export is no failed build: the cells then build their own, as before.
            if why := export_build(args, Path(args.export)):
                log(f"no export: {why}")
        return 1 if failed else 0
    Path(args.fixtures).mkdir(parents=True, exist_ok=True)
    if args.prebuilt and args.command in ("matrix", "daemon", "chat"):
        args.prebuilt_bins = install_prebuilt(args, Path(args.prebuilt))

    parts = ["daemon", "chat", "webview"] if args.command == "matrix" else [args.command]
    results: list[dict] = []
    if args.command in ("matrix", "fixtures"):
        for scale in scales:
            results.append(part_fixtures(args, scale, out_root))
    for part in (p for p in parts if p != "fixtures"):
        if failed := prebuild(args, part, out_root):
            print_result(failed)
            results.append(failed)
            continue
        for scale in (scales if part != "webview" else scales[:1]):
            for load in loads:
                results.extend(run_part(args, part, scale, load, out_root))
    write_outputs(results, out_root)
    return 0 if all(r.get("exit", 0) == 0 for r in results) else 1


if __name__ == "__main__":
    sys.exit(main())
