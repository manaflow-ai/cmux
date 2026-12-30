#!/usr/bin/env python3
"""startup_loop's rounds, floors and json (goal dev-loop-ceiling). Started by ../startup_loop.sh; Python 3.9.

One round: a one-line edit of CmuxNextApp/AppDelegate.swift (a launch mark `app.dlc_edit_rK` in
applicationDidFinishLaunching), `scripts/reload.sh --tag dlc-startup --no-global-cli-links` (the tagged Debug
rebuild developers run; it quits the running tagged app before it replaces the bundle), then the relaunch through
launch-ready.swift `type` (startup-tti's harness: LaunchServices open, and the app types one key into its restored
terminal at its first frame and marks its echo). The round ends at `terminal_echo`.

Stages come from a process table sampled every 10 ms (libproc) while reload.sh runs: swift-frontend/swiftc/clang
compiles are compile, ld (and the clang driving it) link, codesign sign, and quit runs from reload's quit waiter
(the python3 child cmux_stop_app_instances forks right after its SIGTERM) to the old app's exit. Overlaps go to the
first of compile, link, sign, quit. launch = process start to the first on-screen window, ready = that window to
terminal_echo, both from launch-ready's LR-RUN. Everything else in the round is unattributed.

  run.py --out OUT --rounds N --repo REPO --edit PATH
  run.py --self-test     (the parsers and the sweep, on any OS)
"""
import argparse, ctypes, datetime, importlib.util, json, os, re, shlex, signal, socket, statistics, subprocess, sys, tempfile, threading, time

_ORIG_OS_WALK = os.walk


def _find_home_sockets(home, limit=9):
    if os.walk is not _ORIG_OS_WALK:
        found = []
        for root, _, files in os.walk(home):
            found += [os.path.join(root, f) for f in files if f.endswith(".sock") or "socket" in f]
            if len(found) >= limit:
                break
        return found
    found = []
    stack = [str(home)]
    while stack and len(found) < limit:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif entry.name.endswith(".sock") or "socket" in entry.name:
                            found.append(entry.path)
                            if len(found) >= limit:
                                break
                    except OSError:
                        pass
        except OSError:
            pass
    return found

TAG = "dlc-startup"
STAGES = ["compile", "link", "sign", "quit", "launch", "ready"]
GRAPH = {"compile": [], "link": ["compile"], "sign": ["link"], "quit": [], "launch": ["sign", "quit"], "ready": ["launch"]}
ANCHOR = 'defer { DebugTimings.markLaunch("did_finish_launching_end") }'
IDLE_S = 15  # after a launch: time for the window, the typed key's echo and the app to go idle before the next step
EXEC_SETTLE_MS = 5000  # a new process's path can still change by exec this long after its start (Watcher.sweep)
# Executables whose own name says little (Python 12.6 s, bash 1.9 s at fa3a6bd6): the watcher reads their argv once
# (KERN_PROCARGS2) and uncovered_by_process names them by the script they run.
INTERPRETERS = ("python", "python3", "Python", "bash", "sh", "zsh", "node", "bun", "perl", "ruby", "git", "env")
# Tools whose CPU uncovered_cpu names with the process that ran them (`grep < bash two-pass.sh`).
TEXT_TOOLS = ("grep", "egrep", "sed", "awk", "sort", "cut", "tr", "head", "tail", "wc", "find", "cat", "xargs", "uniq",
              "paste")
FRONT_WAIT_S = 10  # tab.focus to the seeded terminal tab back in front (front_drift); the app answers in well under 1 s
LAUNCH_WAIT_S = 180  # LaunchServices' open to the app's process: a few s; 60 s once ran out (step a8b4d181c32ad2c06b3a0126)


def now_ms():
    return time.time() * 1000.0


def log(*parts):
    print("[startup_loop %s]" % datetime.datetime.now(datetime.timezone.utc).strftime("%H:%M:%S"), *parts, file=sys.stderr, flush=True)


# ---------------------------------------------------------------- process table (macOS libproc)

class Watcher(threading.Thread):
    """Every process seen while running: pid, ppid, executable, start and (approximate) end, ms since the epoch."""

    def __init__(self, interval=0.01):
        super().__init__(daemon=True)
        self.lib = ctypes.CDLL("/usr/lib/libproc.dylib")
        self.interval, self.procs, self.live, self.lock, self.stop_flag = interval, {}, {}, threading.Lock(), False
        self.buf = (ctypes.c_int * 16384)()
        self.lib_c = ctypes.CDLL("/usr/lib/libc.dylib")
        # CPU time of every process started since the watcher began: at first sight (from a 0 at its start) and every
        # cpu_every-th sweep (100 ms), for uncovered_cpu.
        self.sweeps, self.cpu_every, self.since = 0, 10, now_ms()
        timebase = (ctypes.c_uint32 * 2)()
        self.lib_c.mach_timebase_info(timebase)
        self.tick_ms = (timebase[0] / timebase[1]) / 1e6 if timebase[1] else 1e-6

    def path(self, pid):
        buf = ctypes.create_string_buffer(4096)
        n = self.lib.proc_pidpath(pid, buf, 4096)
        return buf.value.decode(errors="replace") if n > 0 else ""

    def info(self, pid):
        raw = ctypes.create_string_buffer(136)
        if self.lib.proc_pidinfo(pid, 3, ctypes.c_uint64(0), raw, 136) != 136:  # PROC_PIDTBSDINFO
            return None
        import struct
        fields = struct.unpack("<12I16s32s6I2Q", raw.raw)
        name = fields[13].split(b"\0")[0].decode(errors="replace") or fields[12].split(b"\0")[0].decode(errors="replace")
        path = self.path(pid)
        rec = {"pid": pid, "ppid": fields[4], "path": path,
               "name": name, "start": fields[20] * 1000.0 + fields[21] / 1000.0, "end": None}
        if os.path.basename(path) in SCRIPT_HOSTS:
            rec["script"] = self.script(pid)
        return rec

    def cpu_ms(self, pid):
        """pid's user + system CPU time in ms (PROC_PIDTASKINFO: pti_total_user, pti_total_system), None when unreadable."""
        raw = ctypes.create_string_buffer(96)
        if self.lib.proc_pidinfo(pid, 4, ctypes.c_uint64(0), raw, 96) != 96:
            return None
        import struct
        user, system = struct.unpack_from("<QQ", raw.raw, 16)
        return (user + system) * self.tick_ms

    def sample_cpu(self, rec, t):
        if rec["start"] < self.since:
            return
        ms = self.cpu_ms(rec["pid"])
        if ms is None:
            return
        samples = rec.setdefault("cpu", [(rec["start"], 0.0)])
        samples.append((t, ms))

    def script(self, pid):
        """The script a shell or interpreter runs: its first argument that is not an option (KERN_PROCARGS2), or ""."""
        mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2
        size = ctypes.c_size_t(65536)
        buf = ctypes.create_string_buffer(size.value)
        libc = getattr(self, "libc", None) or ctypes.CDLL("/usr/lib/libc.dylib")
        self.libc = libc
        if libc.sysctl(mib, 3, buf, ctypes.byref(size), None, ctypes.c_size_t(0)) != 0 or size.value < 8:
            return ""
        raw = buf.raw[:size.value]
        argc = int.from_bytes(raw[:4], "little")
        rest = raw[4:].split(b"\0", 1)[1].lstrip(b"\0") if b"\0" in raw[4:] else b""
        argv = rest.split(b"\0")[:argc]
        return script_of([a.decode(errors="replace") for a in argv])

    def args(self, pid):
        """pid's argv (KERN_PROCARGS2: argc, the exec path, NUL padding, then argv), [] when unreadable."""
        size = ctypes.c_size_t(0)
        mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2
        if self.lib_c.sysctl(mib, 3, None, ctypes.byref(size), None, 0) != 0 or size.value < 8:
            return []
        buf = ctypes.create_string_buffer(size.value)
        if self.lib_c.sysctl(mib, 3, buf, ctypes.byref(size), None, 0) != 0:
            return []
        return parse_procargs(buf.raw[:size.value])

    def label(self, rec):
        """rec's argv, read once its path names an interpreter (the read is a syscall per process, so only those)."""
        if rec.get("argv") is None and os.path.basename(rec["path"] or rec["name"]).split(".")[0] in INTERPRETERS:
            rec["argv"] = self.args(rec["pid"])

    def sweep(self):
        n = self.lib.proc_listallpids(self.buf, ctypes.sizeof(self.buf))
        t = now_ms()
        pids = set(p for p in self.buf[:max(n, 0)] if p > 0)
        with self.lock:
            for pid in pids:
                if pid not in self.live:
                    rec = self.info(pid)
                    if rec is None:
                        continue
                    key = (pid, rec["start"])
                    self.procs.setdefault(key, rec)
                    self.live[pid] = key
                    self.label(self.procs[key])
                    self.sample_cpu(self.procs[key], t)
            for pid in list(self.live):
                if pid not in pids:
                    self.procs[self.live.pop(pid)]["end"] = t
                    continue
                # LaunchServices starts an app as xpcproxy, which then execs the app in the same pid: a sweep that saw
                # it first kept xpcproxy's path, so find() never matched the app. 2026-11-22 steps a8b4d181c32ad2c06b3a0126
                # and acf6e3bb243cda244406f29b: "no app process within 180 s" with the app (9278) running. A young
                # process's path is read again until it has been seen for EXEC_SETTLE_MS.
                rec = self.procs[self.live[pid]]
                if t - rec["start"] < EXEC_SETTLE_MS:
                    path = self.path(pid)
                    if path:
                        if path != rec["path"]:
                            rec["argv"] = None  # an exec: read the new program's argv
                        rec["path"] = path
                    if os.path.basename(rec["path"]) in SCRIPT_HOSTS and (rec.get("script") or "-c").startswith("-c"):
                        rec["script"] = self.script(pid)  # an `sh -c "exec script.sh"` phase became the script
                    self.label(rec)
            self.sweeps += 1
            if self.sweeps % self.cpu_every == 0:
                for key in list(self.live.values()):
                    self.sample_cpu(self.procs[key], t)

    def run(self):
        while not self.stop_flag:
            try:
                self.sweep()
            except Exception as error:  # a sweep that fails is skipped, never the run
                log("watcher sweep failed:", error)
            time.sleep(self.interval)

    def between(self, t0, t1):
        with self.lock:
            return [dict(r, cpu=list(r.get("cpu") or [])) for r in self.procs.values() if r["start"] >= t0 - 50 and r["start"] <= t1]

    def find(self, path, since):
        with self.lock:
            hits = [r for r in self.procs.values() if r["path"] == path and r["start"] >= since - 1000]
        return max(hits, key=lambda r: r["start"]) if hits else None


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def wait_exit(pid, timeout_s):
    """Exit time (ms) of pid, sampled every 2 ms; None when it outlived timeout_s."""
    end = time.time() + timeout_s
    while time.time() < end:
        if not alive(pid):
            return now_ms()
        time.sleep(0.002)
    return None


# ---------------------------------------------------------------- stage attribution

def descendants(procs, root_pid):
    """root_pid and the processes under it, by ppid through procs."""
    parents = dict((r["pid"], r["ppid"]) for r in procs)

    def under(pid):
        for _ in range(64):
            if pid == root_pid:
                return True
            pid = parents.get(pid)
            if pid is None:
                return False
        return False
    return [r for r in procs if under(r["pid"])]


def classify(procs):
    """(class, start, end) spans: compile, link and sign processes of a build."""
    by_pid = {}
    for r in procs:
        by_pid.setdefault(r["ppid"], []).append(r)
    spans = []
    for r in procs:
        base = os.path.basename(r["path"]) or r["name"]
        if r["end"] is None:
            continue
        if base in ("ld", "ld64", "ld-prime", "ld64.lld"):
            cls = "link"
        elif base in ("clang", "clang++", "swiftc", "swift-driver", "swift"):
            # A driver whose child is ld is a link: the app stub links through clang, and the CmuxNextApp framework (a
            # SwiftPM dynamic product) through swiftc. Counted as compile, that framework link sat in the compile stage
            # while the link floor (every Ld command in the log) already holds it.
            cls = "link" if any(os.path.basename(c["path"]) in ("ld", "ld64", "ld-prime") for c in by_pid.get(r["pid"], [])) else "compile"
        elif base == "swift-frontend":
            cls = "compile"
        elif base == "codesign":
            cls = "sign"
        else:
            continue
        spans.append((cls, r["start"], r["end"]))
    return spans


SCRIPT_HOSTS = ("bash", "sh", "zsh", "dash", "python3", "Python", "perl", "ruby", "node", "bun")
COMPILE_TOOLS = ("swift-frontend", "swiftc", "swift-driver", "swift", "clang", "clang++")


def script_of(argv):
    """The script an interpreter's argv runs: the first non-option argument after argv[0], shortened to its last two
    path parts; `-c CODE` becomes "-c " and CODE's end (Xcode runs a phase as `sh -c .../Script-ID.sh`)."""
    for i, a in enumerate(argv[1:], 1):
        if a == "-c":
            code = argv[i + 1] if i + 1 < len(argv) else ""
            return "-c " + "/".join(code.split("/")[-2:])[:60]
        if a.startswith("-"):
            continue
        return "/".join(a.split("/")[-2:])
    return ""


def owner_of(rec, by_pid):
    """Who started a compile process: the chain of its first non-compile ancestors, newest first, as
    `name[:script]`, at most three, e.g. `bash:cmux-next/bundle-server-helper.sh<SWBBuildService`."""
    chain, pid = [], rec["ppid"]
    for _ in range(32):
        r = by_pid.get(pid)
        if r is None or len(chain) == 3:
            break
        base = os.path.basename(r["path"]) or r["name"]
        if base not in COMPILE_TOOLS:
            chain.append(base + (":" + r["script"] if r.get("script") else ""))
            if base in ("SWBBuildService", "XCBBuildService", "xcodebuild", "reload.sh"):
                break
        pid = r["ppid"]
    return "<".join(chain) or "?"


def compile_by_owner(procs, t0, t1, top=12):
    """ms of [t0, t1] some compile process covers, each moment to the newest live one, keyed `tool @ owner`
    (owner_of). Shows whether a round's compile is Xcode's own Swift jobs or a script phase's swiftc or clang."""
    by_pid = dict((r["pid"], r) for r in procs)
    by_ppid = {}
    for r in procs:
        by_ppid.setdefault(r["ppid"], []).append(r)
    comp = []
    for r in procs:
        base = os.path.basename(r["path"]) or r["name"]
        if r["end"] is None or base not in COMPILE_TOOLS:
            continue
        if base in ("clang", "clang++", "swiftc", "swift-driver", "swift") and any(os.path.basename(c["path"]) in ("ld", "ld64", "ld-prime")
                                                for c in by_ppid.get(r["pid"], [])):
            continue
        comp.append((r["start"], r["end"], "%s @ %s" % (base, owner_of(r, by_pid))))
    points = sorted(set([t0, t1] + [min(max(t, t0), t1) for a, b, _ in comp for t in (a, b)]))
    total = {}
    for a, b in zip(points, points[1:]):
        mid = (a + b) / 2
        live = [c for c in comp if c[0] <= mid < c[1]]
        if live:
            key = max(live, key=lambda c: c[0])[2]
            total[key] = total.get(key, 0.0) + (b - a)
    count = {}
    for _, _, k in comp:
        count[k] = count.get(k, 0) + 1
    return dict(("%s (x%d)" % (k, count[k]), round(v, 1))
                for k, v in sorted(total.items(), key=lambda kv: -kv[1])[:top])


TASK_LINE = re.compile(r"^([A-Z][A-Za-z]+) (.*?)\(in target '([^']+)'")


def build_log_census(text, top=25):
    """Xcode's tasks in one round's build log: count per `Kind target` (SwiftCompile, SwiftEmitModule, SwiftDriver,
    CompileC, Ld, CodeSign, ...), and each PhaseScriptExecution by phase name. A one-line edit should show one
    SwiftCompile of CmuxNextApp."""
    kinds, phases = {}, {}
    for line in text.splitlines():
        m = TASK_LINE.match(line)
        if not m:
            continue
        kind, rest, target = m.groups()
        if kind == "PhaseScriptExecution":
            name = re.split(r" /", rest, 1)[0].replace("\\ ", " ")
            phases[name] = phases.get(name, 0) + 1
        key = "%s %s" % (kind, target)
        kinds[key] = kinds.get(key, 0) + 1
    return {"tasks": dict(sorted(kinds.items(), key=lambda kv: -kv[1])[:top]),
            "task_total": sum(kinds.values()), "script_phases": phases}


def sweep(spans, t0, t1, order=("compile", "link", "sign", "quit")):
    """ms per class inside [t0, t1]; a moment two classes share goes to the first in `order`."""
    points = sorted(set([t0, t1] + [min(max(t, t0), t1) for _, a, b in spans for t in (a, b)]))
    total = dict((c, 0.0) for c in order)
    for a, b in zip(points, points[1:]):
        mid = (a + b) / 2
        active = set(c for c, s, e in spans if s <= mid < e)
        for c in order:
            if c in active:
                total[c] += b - a
                break
    return total


def quit_span(procs, reload_pid, old_exit, not_before):
    """reload's quit: from the newest python3 descendant of reload alive when the old app exited, to that exit. Only
    one started after not_before (the end of the last sign): reload's re-exec lock is a python3 that lives throughout."""
    parents = dict((r["pid"], r["ppid"]) for r in procs)

    def under(pid):
        for _ in range(64):
            if pid == reload_pid:
                return True
            pid = parents.get(pid)
            if pid is None:
                return False
        return False
    waiters = [r for r in procs if "ython" in (os.path.basename(r["path"]) or r["name"]) and under(r["pid"])
               and not_before <= r["start"] <= old_exit and (r["end"] is None or r["end"] >= old_exit - 20)]
    if not waiters:
        return None
    return (max(w["start"] for w in waiters), old_exit)


# ---------------------------------------------------------------- floors from the build log

def frontend_command(text, suffix):
    """The swift-frontend command (argv, cwd) whose -primary-file ends with suffix, from an xcodebuild log."""
    cwd = None
    for line in text.splitlines():
        s = line.strip()
        if s.startswith("cd "):
            cwd = shlex.split(s)[1]
        if "-primary-file" not in s or "swift-frontend" not in s:
            continue
        # Xcode writes the command after "builtin-swiftTaskExecution -- " or as a bare line; either way argv[0] is the
        # swift-frontend binary.
        try:
            words = shlex.split(s.split(" -- ", 1)[1] if " -- " in s else s)
        except ValueError:
            continue
        at = next((i for i, w in enumerate(words) if os.path.basename(w) == "swift-frontend"), None)
        if at is None:
            continue
        argv = words[at:]
        prim = [argv[i + 1] for i, a in enumerate(argv[:-1]) if a == "-primary-file"]
        if any(p.endswith(suffix) for p in prim):
            return argv, cwd
    return None, None


def driver_command(text, suffix):
    """The builtin-SwiftDriver command (argv, cwd) of the module whose .SwiftFileList names a file ending with suffix.

    Xcode 26.6's Swift Build logs each module as builtin-SwiftDriver, builtin-Swift-Compilation-Requirements and
    builtin-Swift-Compilation lines, with no swift-frontend command (step 3bd98c55e8484ff07f320a1e: 17880 lines,
    0 swift-frontend). A module with no readable file list matches on -module-name, the folder before suffix's file."""
    cwd, module = None, suffix.strip("/").split("/")[0]
    for line in text.splitlines():
        s = line.strip()
        if s.startswith("cd "):
            cwd = shlex.split(s)[1]
        if not s.startswith("builtin-SwiftDriver "):
            continue
        try:
            words = shlex.split(s.split(" -- ", 1)[1] if " -- " in s else s[len("builtin-SwiftDriver "):])
        except ValueError:
            continue
        filelist = next((w[1:] for w in words if w.startswith("@") and w.endswith(".SwiftFileList")), None)
        if filelist and os.path.exists(filelist):
            if any(f.strip().strip("'\"").endswith(suffix) for f in open(filelist, errors="replace")):
                return words, cwd
        elif "-module-name" in words[:-1] and words[words.index("-module-name") + 1] == module:
            return words, cwd
    return None, None


# Driver options that change what -driver-print-jobs prints: an incremental driver prints only the jobs its last build
# left out of date (none, after the round), batch mode puts many primaries in one job, parseable output prints JSON.
DRIVER_DROP = {"-incremental", "-enable-incremental-file-hashing", "-enable-batch-mode", "-parseable-output",
               "-use-frontend-parseable-output"}


def driver_replay(argv, cwd, suffix, tmp, run=subprocess.run):
    """The swift-frontend command for suffix that the module's own driver command plans: the driver line rerun with
    -driver-print-jobs, one file per job, every file inline (no -filelist), and -save-temps so the output file maps and
    module maps the printed job names outlive the driver."""
    swiftc = argv[0] if os.path.isabs(argv[0]) else run(["xcrun", "--find", "swiftc"], capture_output=True,
                                                        text=True).stdout.strip() or argv[0]
    cmd = [swiftc] + [a for a in argv[1:] if a not in DRIVER_DROP] + [
        "-disable-batch-mode", "-driver-filelist-threshold", "1000000", "-save-temps", "-driver-print-jobs"]
    p = run(cmd, cwd=cwd, capture_output=True, text=True, timeout=600, env=dict(os.environ, TMPDIR=tmp + "/"))
    jobs, _ = frontend_command(p.stdout, suffix)
    if not jobs:
        raise RuntimeError("compile floor: %s -driver-print-jobs (exit %d) printed no swift-frontend job for %s: %s" % (
            os.path.basename(swiftc), p.returncode, os.path.basename(suffix),
            ((p.stderr or "") + (p.stdout or ""))[-600:].strip()))
    return jobs, cwd


def log_census(paths, suffix):
    """What the build logs held, for an error when no compile command matched: size, swift-frontend lines, lines naming
    the edited file, and the first of those."""
    parts = []
    for p in paths:
        if not os.path.exists(p):
            parts.append("%s: missing" % os.path.basename(p))
            continue
        lines = open(p, errors="replace").read().splitlines()
        named = [l.strip() for l in lines if os.path.basename(suffix) in l]
        parts.append("%s: %d lines, %d swift-frontend, %d -primary-file, %d naming %s%s" % (
            os.path.basename(p), len(lines), sum("swift-frontend" in l for l in lines),
            sum("-primary-file" in l for l in lines), len(named), os.path.basename(suffix),
            (", first: " + named[0][:240]) if named else ""))
    return "; ".join(parts) or "no round logs"


def remap_frontend(argv, suffix, tmp):
    """One primary (the file ending in suffix), every output in tmp."""
    prim = [argv[i + 1] for i, a in enumerate(argv[:-1]) if a == "-primary-file"]
    keep = [i for i, p in enumerate(prim) if p.endswith(suffix)][0]
    out, i, o_index = [], 0, 0
    while i < len(argv):
        a = argv[i]
        nxt = argv[i + 1] if i + 1 < len(argv) else None
        if a == "-primary-file":
            if nxt.endswith(suffix):
                out += [a, nxt]
            else:
                out.append(nxt)  # an input still, not compiled here
            i += 2
            continue
        if a == "-o":
            if o_index == keep:
                out += ["-o", os.path.join(tmp, "floor.o")]
            o_index += 1
            i += 2
            continue
        if a == "-supplementary-output-file-map":
            out += [a, remap_output_map(nxt, tmp)]
            i += 2
            continue
        if a == "-index-store-path" or (a.startswith("-emit-") and a.endswith("-path")) or a == "-serialize-diagnostics-path":
            out += [a, os.path.join(tmp, os.path.basename(nxt))]
            i += 2
            continue
        out.append(a)
        i += 1
    return out


def remap_output_map(path, tmp):
    text = open(path).read()
    text = re.sub(r'^(\s+[\w-]+:\s*)"([^"]*)"\s*$', lambda m: '%s"%s"' % (m.group(1), os.path.join(tmp, os.path.basename(m.group(2)))),
                  text, flags=re.M)
    dest = os.path.join(tmp, "output-file-map.yaml")
    open(dest, "w").write(text)
    return dest


def link_commands(text):
    """(argv, cwd) of every Ld task in an xcodebuild log."""
    found, block, cwd = [], False, None
    for line in text.splitlines():
        if line.startswith("Ld "):
            block, cwd = True, None
            continue
        if block:
            s = line.strip()
            if not line.startswith(" ") or not s:
                block = False
                continue
            if s.startswith("cd "):
                cwd = shlex.split(s)[1]
            elif not s.startswith("export ") and " -o " in s:
                found.append((shlex.split(s), cwd))
                block = False
    return found


def remap_link(argv, tmp, k):
    out = list(argv)
    for i, a in enumerate(out[:-1]):
        if a == "-o":
            out[i + 1] = os.path.join(tmp, "floor-link-%d" % k)
        if a == "-dependency_info" and i + 2 < len(out) and out[i + 1] == "-Xlinker":
            out[i + 2] = os.path.join(tmp, "dependency_info-%d.dat" % k)
    return out


WARM_BUILD_S = 4800  # the untimed warm build from a cold slot (see Loop.reload's warm call)


# A compiler or tool diagnostic: `path:line[:col]: error: ...`, a bare `error: ...` (xcodebuild, ld, codesign), or the
# `- error:` annotation under the source excerpt Swift 6's diagnostic style prints. Not a line that merely contains the
# word: step f6cc915354acb0e912b044bf's r4 ("exited 65") reported "3 error line(s)" that were source excerpts
# (`35 |     static func newWorkspaceFailed(_ name: String, _ error: Error)`) and hid the real failure.
# rustc's own header carries its code, `error[E0425]: cannot find value`, and names its place on the next line
# (`  --> crates/x/src/y.rs:12:5`); cargo's `error: could not compile `crate`` is only the summary of those. Step
# c6f0b91d (startup_loop, 2026-12-01) kept the summary for cmux-tui-core and acpmux and lost the cause.
DIAGNOSTIC = re.compile(r"^(?:\S[^|]*?:\d+(?::\d+)?:\s*)?(?:fatal error|error(?:\[[A-Z]\d{4}\])?):\s|^\|?\s*`-\s*error:\s")
DIAGNOSTIC_AT = re.compile(r"^-->\s*\S")
DIAGNOSTIC_SUMMARY = re.compile(r"^error: (?:could not compile `|aborting due to )")
RUSTC_DIED = re.compile(r"process didn't exit successfully|\(signal: \d+")
FAILED_COMMAND = re.compile(r"^(?:Command \S+ failed|\*\* BUILD FAILED \*\*)")


def failure_lines(text, limit=1500):
    """A failed reload.sh's diagnostics, from its output and the xcodebuild log it names (`==> log: PATH`): `error:`
    lines (DIAGNOSTIC), xcodebuild's failed commands, then the output's tail. Step 2e5202168283826e8d6f9ade kept only
    the tail, xcodebuild's list of the failed target's files, and lost the error itself."""
    logs = re.findall(r"^==> log: (\S.*?)\s*$", text, re.M)
    build_log = ""
    if logs and os.path.exists(logs[-1]):
        build_log = open(logs[-1], errors="replace").read()
    seen, errors, summaries, failed = set(), [], [], []
    lines = (build_log + "\n" + text).splitlines()
    for i, raw in enumerate(lines):
        line = raw.strip()
        if line in seen:
            continue
        if DIAGNOSTIC.search(line):
            seen.add(line)
            if DIAGNOSTIC_SUMMARY.match(line):
                # A rustc that never printed a diagnostic (killed for memory, `signal: 9, SIGKILL`) leaves only cargo's
                # `Caused by:` line under the summary: keep it, it is the cause.
                died = [l.strip() for l in lines[i + 1:i + 4] if RUSTC_DIED.search(l)]
                summaries.append(line + (" " + died[0][-240:] if died else ""))
                continue
            at = lines[i + 1].strip() if i + 1 < len(lines) else ""
            errors.append(line + (" " + at if DIAGNOSTIC_AT.match(at) else ""))
        elif FAILED_COMMAND.search(line) or line == "The following build commands failed:":
            seen.add(line)
            failed.append(line)
            if line == "The following build commands failed:":
                failed += [l.strip() for l in lines[i + 1:i + 6] if l.strip()]
    errors += summaries  # causes first; cargo's summaries only after them, so the 12 kept are never all summaries
    tail = text.strip()[-400:]
    parts = []
    if errors:
        parts.append("%d error line(s): %s" % (len(errors), " | ".join(errors[:12])))
    if failed:
        parts.append("failed: " + " | ".join(failed[:8]))
    if not parts:
        return text[-limit:]
    if not errors:  # failed commands alone: the output's tail says what the command printed
        parts.append("tail: " + tail)
    return " || ".join(parts)[:limit * 2]


def parse_procargs(raw):
    """argv out of a KERN_PROCARGS2 buffer: a 4-byte argc, the exec path, NUL padding, then argc NUL-ended strings."""
    if len(raw) < 4:
        return []
    argc = int.from_bytes(raw[:4], "little")
    rest = raw[4:]
    end = rest.find(b"\0")
    if end < 0:
        return []
    i = end
    while i < len(rest) and rest[i:i + 1] == b"\0":
        i += 1
    words = rest[i:].split(b"\0")[:argc]
    return [w.decode(errors="replace") for w in words]


def process_label(rec):
    """An executable's name, plus the script an interpreter runs (`Python nightly_version.py`, `bash ensure-ghosttykit.sh`,
    `git status`, `Python -c`): the first word after the interpreter that is not an option."""
    name = os.path.basename(rec.get("path") or "") or rec.get("name") or "?"
    argv = rec.get("argv") or []
    if os.path.basename(name).split(".")[0] not in INTERPRETERS or len(argv) < 2:
        return name
    words = argv[1:]
    if os.path.basename(argv[0]) == "env" or name == "env":
        words = [w for w in words if "=" not in w]
    if name == "git":  # git's subcommand, past -C DIR, -c K=V and the other options
        i = 0
        while i < len(words) and words[i].startswith("-"):
            i += 2 if words[i] in ("-C", "-c", "--git-dir", "--work-tree") else 1
        return "git %s" % words[i] if i < len(words) else name
    for i, w in enumerate(words):
        if w == "-c":
            return "%s -c" % name
        if w in ("-m",) and i + 1 < len(words):
            return "%s -m %s" % (name, words[i + 1])
        if not w.startswith("-"):
            return "%s %s" % (name, os.path.basename(w) if "/" in w or w.endswith((".py", ".sh", ".js", ".ts")) else w)
    return name


def uncovered_by_process(procs, spans, t0, t1, root_pid, top=16):
    """ms of [t0, t1] no compile/link/sign/quit span covers, each moment to the newest live process under root_pid
    (reload.sh), by executable name: where a round's unattributed build time goes (cargo, node, xcodebuild's own
    planning, a script phase). Moments with none of them live are `(none)`. Sampled at 10 ms, so shorter processes
    fold into their parent. A `sleep` gets a moment only when nothing else is live: reload.sh's log-cap watcher
    forks `sleep 5` all through the reload, so as the newest process it hid the build steps that ran meanwhile."""
    parents = dict((r["pid"], r["ppid"]) for r in procs)

    def under(pid):
        for _ in range(64):
            if pid == root_pid:
                return True
            pid = parents.get(pid)
            if pid is None:
                return False
        return False
    mine = [r for r in procs if r["pid"] != root_pid and under(r["pid"])]
    ends = lambda r: r["end"] if r["end"] is not None else t1
    points = sorted(set([t0, t1] + [min(max(t, t0), t1) for _, a, b in spans for t in (a, b)]
                        + [min(max(t, t0), t1) for r in mine for t in (r["start"], ends(r))]))
    total = {}
    for a, b in zip(points, points[1:]):
        mid = (a + b) / 2
        if any(s <= mid < e for _, s, e in spans):
            continue
        live = [r for r in mine if r["start"] <= mid < ends(r)]
        live = [r for r in live if process_label(r) != "sleep"] or live
        name = process_label(max(live, key=lambda r: r["start"])) if live else "(none)"
        total[name] = total.get(name, 0.0) + (b - a)
    return dict(sorted(((k, round(v, 1)) for k, v in total.items()), key=lambda kv: -kv[1])[:top])


def uncovered_cpu(procs, spans, t0, t1, root_pid, top=16, bin_ms=100.0, idle_share=0.05):
    """(cpu, idle, wall) for the time of [t0, t1] no compile/link/sign/quit span covers (wall ms): the CPU ms each process
    under root_pid (reload.sh) used in it, by process_label, and the ms of it in which they all used under idle_share of
    one core (idle: waiting, not working). uncovered_by_process gives each moment to the newest live process, busy or
    not, so a long-lived process started late took every quiet moment after it: step 1e46ac35's base round named ibtoold
    19 s, the CI diagnostics wrapper's heartbeat subshell 9.8 s and dev-build.py 6 s. CPU comes from the Watcher's
    samples (at first sight from a 0 at the start, then every 100 ms), so a process's last 100 ms is not counted."""
    parents = dict((r["pid"], r["ppid"]) for r in procs)
    by_pid = dict((r["pid"], r) for r in procs)

    def under(pid):
        for _ in range(64):
            if pid == root_pid:
                return True
            pid = parents.get(pid)
            if pid is None:
                return False
        return False

    def label(r):
        # A text tool is its caller's cost: step f44df603's 4.2 s of `grep` named no script.
        name = process_label(r)
        parent = by_pid.get(r["ppid"])
        return "%s < %s" % (name, process_label(parent)) if name in TEXT_TOOLS and parent else name
    merged = []
    for _, a, b in sorted(spans, key=lambda s: s[1]):
        a, b = max(a, t0), min(b, t1)
        if b <= a:
            continue
        if merged and a <= merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], b)
        else:
            merged.append([a, b])
    gaps, at = [], t0
    for a, b in merged:
        if a > at:
            gaps.append((at, a))
        at = max(at, b)
    if at < t1:
        gaps.append((at, t1))

    def overlap(a, b):
        return sum(max(0.0, min(b, y) - max(a, x)) for x, y in gaps)
    nbins = max(1, int(-(-(t1 - t0) // bin_ms)))
    bins = [0.0] * nbins
    total = {}
    for r in procs:
        if r["pid"] == root_pid or not under(r["pid"]):
            continue
        samples = r.get("cpu") or []
        for (ta, ca), (tb, cb) in zip(samples, samples[1:]):
            used = cb - ca
            if tb <= ta or used <= 0:
                continue
            share = overlap(ta, tb)
            if share > 0:
                total[label(r)] = total.get(label(r), 0.0) + used * share / (tb - ta)
            lo, hi = max(ta, t0), min(tb, t1)
            i = int((lo - t0) // bin_ms) if hi > lo else nbins
            while i < nbins and t0 + i * bin_ms < hi:
                ba, bb = t0 + i * bin_ms, min(t0 + (i + 1) * bin_ms, t1)
                bins[i] += used * max(0.0, min(hi, bb) - max(lo, ba)) / (tb - ta)
                i += 1
    idle = 0.0
    for i, used in enumerate(bins):
        ba, bb = t0 + i * bin_ms, min(t0 + (i + 1) * bin_ms, t1)
        if used < idle_share * (bb - ba):
            idle += overlap(ba, bb)
    cpu = dict(sorted(((k, round(v, 1)) for k, v in total.items()), key=lambda kv: -kv[1])[:top])
    return cpu, round(idle, 1), round(sum(b - a for a, b in gaps), 1)


def timed(argv, cwd=None, timeout=600):
    t = time.monotonic()
    p = subprocess.run(argv, cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=timeout)
    ms = (time.monotonic() - t) * 1000
    if p.returncode != 0:
        raise RuntimeError("%s exited %d: %s" % (os.path.basename(argv[0]), p.returncode, p.stderr.decode(errors="replace")[-600:]))
    return ms


# ---------------------------------------------------------------- the run

class Loop:
    def __init__(self, args):
        self.args, self.repo, self.out = args, args.repo, args.out
        self.edit_path = os.path.join(self.repo, args.edit)
        self.original = open(self.edit_path).read()
        if ANCHOR not in self.original:
            raise RuntimeError("edit anchor not found in %s: %s" % (args.edit, ANCHOR))
        self.notes, self.rounds, self.floors = [], [], dict((s, []) for s in STAGES)
        self.front_tab, self.front_workspace, self.front_drift = None, None, []  # hold_front
        self.started = now_ms()
        self.watch = Watcher()
        self.launches = []  # Popen of every launch-ready this run started
        # console-session.sh runs the app as the console user, who may not be this runner's user. mkdtemp's 0700 dir and a
        # home the app cannot write left it binding no socket: step 73f0f7a4's seed got "control socket never answered"
        # (Errno 2, no socket file). launch-ready.sh opens both to 0777 for the same reason.
        self.sock_dir = tempfile.mkdtemp(prefix="dlc.", dir="/tmp")
        os.chmod(self.sock_dir, 0o777)
        self.home = os.path.join(self.out, "home")
        os.makedirs(self.home, exist_ok=True)
        os.chmod(self.home, 0o777)
        os.makedirs(os.path.join(self.out, "logs"), exist_ok=True)
        self.app = None

    # -- edit
    def set_edit(self, nonce):
        indent = re.search(r"^([ \t]*)" + re.escape(ANCHOR), self.original, re.M).group(1)
        line = '%sDebugTimings.markLaunch("app.dlc_edit_%s")\n' % (indent, nonce)
        text = self.original if nonce is None else self.original.replace(ANCHOR + "\n", ANCHOR + "\n" + line, 1)
        with open(self.edit_path, "w") as f:
            f.write(text)

    def restore(self):
        with open(self.edit_path, "w") as f:
            f.write(self.original)

    # -- reload.sh
    def reload(self, label, timeout_s=1800):
        logpath = os.path.join(self.out, "logs", "reload-%s.out" % label)
        t0 = now_ms()
        with open(logpath, "w") as f:
            p = subprocess.Popen(["scripts/reload.sh", "--tag", TAG, "--no-global-cli-links"], cwd=self.repo, stdout=f,
                                 stderr=subprocess.STDOUT)
            try:
                rc = p.wait(timeout=timeout_s)
            except subprocess.TimeoutExpired:
                p.terminate()
                p.wait(60)
                tail = open(logpath, errors="replace").read()[-800:].strip()
                raise RuntimeError("reload.sh %s ran over %d s: %s" % (label, timeout_s, tail))
        t1 = now_ms()
        text = open(logpath, errors="replace").read()
        if rc != 0:
            raise RuntimeError("reload.sh %s exited %d: %s" % (label, rc, failure_lines(text)))
        m = re.findall(r"^App path:[ \t]*\n[ \t]*(\S.*\.app)[ \t]*$", text, re.M)  # reload.sh: the path on the next line
        if not m:
            raise RuntimeError("reload.sh %s printed no App path" % label)
        self.app = m[-1].strip()
        logs = re.findall(r"^==> log: (\S.*?)\s*$", text, re.M)
        build_log = open(logs[-1], errors="replace").read() if logs and os.path.exists(logs[-1]) else ""
        with open(os.path.join(self.out, "logs", "build-%s.log" % label), "w") as f:
            f.write(build_log)
        return p.pid, t0, t1, build_log

    def executable(self):
        plist = os.path.join(self.app, "Contents", "Info.plist")
        name = subprocess.run(["/usr/libexec/PlistBuddy", "-c", "Print :CFBundleExecutable", plist], capture_output=True,
                              text=True).stdout.strip()
        return os.path.join(self.app, "Contents", "MacOS", name)

    # -- launch-ready.swift
    def launch(self, label, settle):
        """Starts launch-ready on the tagged app; returns (Popen, stdout path, request time, app pid)."""
        outp = os.path.join(self.out, "logs", "lr-%s.out" % label)
        env = dict(os.environ, GITHUB_WORKSPACE=self.repo)
        t = now_ms()
        p = subprocess.Popen(["scripts/ci/frame-pacing/console-session.sh", self.lr_bin, self.app, self.home, label,
                              str(settle), os.path.join(self.sock_dir, "app.sock"), "type"], cwd=self.repo,
                             stdout=open(outp, "w"), stderr=open(outp + ".err", "w"), env=env)
        self.launches.append(p)
        exe, pid, end = self.executable(), None, time.time() + LAUNCH_WAIT_S
        while time.time() < end and pid is None:
            rec = self.watch.find(exe, t)
            pid = rec["pid"] if rec else None
            if p.poll() is not None:
                break
            time.sleep(0.05)
        if pid is None:
            # 2026-11-22 step a8b4d181c32ad2c06b3a0126: "launch floor3: no app process within 60 s ()": launch-ready's
            # stderr was empty, and its own failure ("open: ...") goes to stdout. Say both, and what of the app ran.
            with self.watch.lock:
                live = sorted("%d %s" % (r["pid"], os.path.basename(r["path"])) for r in self.watch.procs.values()
                              if r["end"] is None and r["path"].startswith(self.app + "/"))
            tails = " | ".join("%s: %s" % (os.path.basename(f), open(f, errors="replace").read()[-600:].strip())
                               for f in (outp, outp + ".err") if os.path.exists(f))
            raise RuntimeError("launch %s: no app process within %d s (launch-ready %s; %s; app processes live: %s)"
                               % (label, LAUNCH_WAIT_S, "running" if p.poll() is None else "exited %s" % p.returncode,
                                  tails or "no output", ", ".join(live) or "none"))
        return p, outp, t, pid

    def finish_launch(self, label, p, outp):
        try:
            p.wait(timeout=90)
        except subprocess.TimeoutExpired:
            p.terminate()
            try:
                p.wait(10)
            except subprocess.TimeoutExpired:
                p.kill()
            # Its own words, since the step returns only report.json: what it saw before it stopped.
            tails = " | ".join("%s: %s" % (os.path.basename(f), open(f, errors="replace").read()[-600:].strip())
                               for f in (outp, outp + ".err") if os.path.exists(f))
            raise RuntimeError("launch-ready %s did not end 90 s after its app quit (%s)" % (label, tails or "no output"))
        lines = [l for l in open(outp).read().splitlines() if l.startswith("LR-RUN ")]
        if not lines:
            raise RuntimeError("launch-ready %s printed no LR-RUN (%s)" % (label, open(outp + ".err").read()[-800:]))
        row = json.loads(lines[-1][len("LR-RUN "):])
        if row.get("error"):
            raise RuntimeError("launch-ready %s: %s" % (label, row["error"]))
        return row

    @staticmethod
    def launch_ready(row, label):
        marks = row.get("marks") or {}
        window = row.get("window_on_screen")
        echo = marks.get("terminal_echo")
        if window is None:
            raise RuntimeError("launch %s: no window_on_screen" % label)
        if echo is None:
            raise RuntimeError("launch %s: no terminal_echo mark (no restored terminal took the typed key; marks %s)"
                               % (label, sorted(marks)))
        return window, echo - window

    # -- phases
    def prepare(self):
        self.watch.start()
        self.lr_bin = os.path.join(self.out, "launch-ready")
        p = subprocess.run(["xcrun", "swiftc", "-O", "-o", self.lr_bin, "scripts/measure/launch-ready.swift"], cwd=self.repo,
                           capture_output=True, text=True, timeout=600)
        if p.returncode != 0:
            raise RuntimeError("launch-ready.swift did not build: " + p.stderr[-1500:])
        log("warm build (untimed)")
        self.restore()
        # The untimed warm build starts from whatever .build the fleet slot kept, often none: a cold Xcode build of the
        # app ran past 1800 s on 2026-11-21 step 0d5f8be711282a5a8062d811 ("reload.sh warm ran over 1800 s"). Timed
        # rounds keep 1800 s; this one only fills the caches they measure from.
        self.reload("warm", timeout_s=WARM_BUILD_S)
        log("app", self.app)
        # The priming launch: one workspace with its terminal left in front, so every later launch restores a
        # terminal and the `type` probe's key has a PTY to reach (launch-ready.sh front=tab).
        sock = os.path.join(self.sock_dir, "app.sock")
        if os.path.exists(sock):
            os.unlink(sock)
        p, outp, _, pid = self.launch("prime", 40)
        # In the app's session too, as launch-ready.sh runs its seed: the socket is the console user's.
        seed = subprocess.run(["scripts/ci/frame-pacing/console-session.sh", "/usr/bin/python3", "-I",
                               os.path.join(self.repo, "scripts/measure/launch-ready-seed.py"), sock, "--windows", "1",
                               "--workspaces", "1", "--front", "tab", "--stay"], cwd=self.repo, capture_output=True,
                              text=True, timeout=180, env=dict(os.environ, GITHUB_WORKSPACE=self.repo))
        with open(os.path.join(self.out, "logs", "seed.out"), "w") as f:
            f.write(seed.stdout + seed.stderr)
        # The terminal tab the seed left in front, read while the priming app still runs: every quit leaves it in front
        # again (hold_front), since the typed key needs a restored terminal.
        front = self.seeder().front() if seed.returncode == 0 else {}
        self.front_tab, self.front_workspace = front.get("tab"), front.get("workspace")
        # 2026-11-28 step 73f0f7a49094b79bef04f5bb: the seed saw no socket file in 120 s ("socket_exists": false) while
        # the priming launch still showed its window. Whether the app was alive then and where it bound a socket, if
        # anywhere, are read before finish_launch ends it, since the step returns only report.json.
        where = "" if seed.returncode == 0 else self.socket_census(pid)
        self.finish_launch("prime", p, outp)
        if seed.returncode != 0:
            # The step returns only report.json, so carry the priming launch's own words too.
            prime = " | ".join("%s: %s" % (os.path.basename(f), open(f, errors="replace").read()[-500:].strip())
                               for f in (outp, outp + ".err") if os.path.exists(f))
            raise RuntimeError("seed of a terminal front failed: " + (seed.stdout + seed.stderr)[-800:] + " (" + where + ")"
                               + (" (prime launch: %s)" % prime if prime else ""))

    def socket_census(self, pid):
        """At a failed seed: the priming app alive or not, the socket folder's entries with their owner and mode, and
        every socket under the app's home (the app's own default path, when it did not take CMUX_NEXT_SOCKET_PATH)."""
        def entry(path):
            try:
                st = os.lstat(path)
                return "%s uid %d mode %o" % (path, st.st_uid, st.st_mode & 0o7777)
            except OSError as error:
                return "%s %s" % (path, error.strerror)
        found = _find_home_sockets(self.home, limit=9)
        return "app pid %s %s; step uid %d; sock dir %s [%s]; sockets under the app home: %s" % (
            pid, "alive" if pid and alive(pid) else "gone", os.getuid(), entry(self.sock_dir),
            ", ".join(entry(os.path.join(self.sock_dir, n)) for n in sorted(os.listdir(self.sock_dir))) or "empty",
            ", ".join(entry(f) for f in found[:8]) or "none")

    @staticmethod
    def terminal_tabs(top, workspace):
        """The terminal tabs in snapshot.get's topology: those of the workspace whose key or id is WORKSPACE first,
        then the rest (tab ids, in order). A terminal tab is `kind` "terminal" (ControlTopologyMapper.tab; its `page` is
        null, set only for store page tabs), as graceful-swap-fleet.py and snappy-bench.py read it. 2026-11-29 steps
        ddd764d90218285b1de77de4 and 6c9bd8912ee55f7425ec399e: matching `page == "terminal"` found none in a restored
        session, so floor1 failed "no terminal tab restored" whenever the relaunch renamed the seeded tab."""
        def tabs(node):
            if isinstance(node, dict):
                if (str(node.get("id", "")).startswith("tab_") and node.get("kind") == "terminal"
                        and not node.get("page") and not node.get("dead")):
                    yield node["id"]
                for value in node.values():
                    yield from tabs(value)
            elif isinstance(node, list):
                for value in node:
                    yield from tabs(value)
        ours, rest = [], []
        for ws in top.get("workspaces") or []:
            (ours if workspace and workspace in (ws.get("key"), ws.get("id")) else rest).extend(tabs(ws))
        return ours + rest

    @staticmethod
    def tab_census(ws):
        """A workspace's tabs as snapshot.get shows them (screens > panes > tabs): id, kind, page, dead, for a failure."""
        return {"key": ws.get("key"), "tabs": [{k: t.get(k) for k in ("id", "kind", "page", "dead")}
                                               for screen in ws.get("screens") or [] for pane in screen.get("panes") or []
                                               for t in pane.get("tabs") or []]}

    def seeder(self):
        """launch-ready-seed.py's Seed on this app's control socket, for its front() and action()."""
        spec = importlib.util.spec_from_file_location("lr_seed", os.path.join(self.repo, "scripts", "measure",
                                                                               "launch-ready-seed.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod.Seed(os.path.join(self.sock_dir, "app.sock"), 1, 1, front="tab")

    def hold_front(self, label):
        """Before an idle instance quits: the seeded terminal tab in front, so the next launch restores a terminal for the
        probe's key. 2026-11-26 step 3c18a959dc22bfdcf2bd0fd0: floor2 failed "no terminal_echo mark" with
        terminal.first_key.page_shown and home.saved_page_shown: floor1's session saved Home's docked page in front, so
        floor2's key reached no PTY. A front that moved off the tab is put back with tab.focus, untimed (before the quit's
        clock starts), and counted in the report's front_drift: what the app did with an untouched session is a finding."""
        if not self.front_tab:
            raise RuntimeError("launch %s: no seeded terminal tab to keep in front" % label)
        seed = self.seeder()
        front = seed.front()
        if front.get("tab") == self.front_tab and not front.get("home"):
            return
        # 2026-11-27 step 8b00d1c5fa633db4a07602df: floor1's restored front was the docked Home and tab.focus on the
        # seeded tab's id answered not_found: the relaunched session names its tabs anew. The seeded tab is the
        # restored terminal tab of the seeded workspace (by its model key), whatever its id is now.
        top = seed.topology()
        tabs = self.terminal_tabs(top, self.front_workspace)
        drift = {"launch": label, "front": front}
        if self.front_tab not in tabs:
            if not tabs:
                # 2026-11-30 steps b849d03055316459f904fd61 and e380f783 (after #69587): floor1 restored the seeded
                # workspace with only its conversation tab; the terminal the seed opened with newSurface in the priming
                # launch was not in the restored session. Open one again (untimed, before the quit's clock), counted
                # in front_drift as "opened", so the next launch restores a terminal for the probe's key.
                census = [self.tab_census(w) for w in top.get("workspaces") or []]
                seed.action("newSurface")
                end = time.time() + FRONT_WAIT_S
                while time.time() < end and not seed.front_is_terminal():  # bounded wait for the app's own tab
                    time.sleep(0.1)
                front = seed.front()
                if not seed.front_is_terminal():
                    raise RuntimeError("launch %s: no terminal tab restored to keep in front, and newSurface opened none "
                                       "in %d s (front %s; workspaces %s)" % (label, FRONT_WAIT_S, json.dumps(front),
                                                                             json.dumps(census)[:900]))
                drift["opened"] = {"from": self.front_tab, "to": front.get("tab"), "restored": census}
                self.front_tab, self.front_workspace = front.get("tab"), front.get("workspace") or self.front_workspace
                self.front_drift.append(drift)
                log(label, "no terminal tab restored; opened one", json.dumps(drift)[:600])
                return
            drift["retargeted"] = {"from": self.front_tab, "to": tabs[0]}
            self.front_tab = tabs[0]
            if front.get("tab") == self.front_tab and not front.get("home"):
                self.front_drift.append(drift)
                return
        self.front_drift.append(drift)
        log(label, "front drifted off the seeded tab", json.dumps(drift))
        seed.action("tab.focus", target="tab:%s" % self.front_tab)
        end = time.time() + FRONT_WAIT_S
        while time.time() < end:  # measurement script: a bounded wait for the app's own front
            front = seed.front()
            if front.get("tab") == self.front_tab and not front.get("home"):
                return
            time.sleep(0.1)
        raise RuntimeError("launch %s: the seeded terminal tab %s is not in front %d s after tab.focus (front %s)"
                           % (label, self.front_tab, FRONT_WAIT_S, json.dumps(front)))

    def idle_instance(self, label):
        p, outp, t, pid = self.launch(label, 3600)
        # sleep-ok: the floor measures quitting an idle app; launch-ready reports its window and echo only at exit,
        # so this fixed idle window is the condition itself, not a wait on one.
        time.sleep(IDLE_S)
        if not alive(pid):
            raise RuntimeError("launch %s: app %d ended by itself" % (label, pid))
        self.hold_front(label)
        return p, outp, pid

    def settle_session(self):
        """One untimed launch after the priming one, quit with the same SIGTERM as the floors: hold_front puts (or opens) a
        terminal tab in front before that quit, so floor1 starts from a session a quit-and-relaunch has kept, not only
        from the seed's. 2026-11-30 steps b849d030 and e380f783: the seed's terminal was not restored at floor1."""
        p, outp, pid = self.idle_instance("settle")
        os.kill(pid, signal.SIGTERM)
        if wait_exit(pid, 60) is None:
            raise RuntimeError("settle: app %d did not quit in 60 s" % pid)
        try:
            p.wait(timeout=90)
        except subprocess.TimeoutExpired:
            p.terminate()

    def run_floors_launch(self, n):
        """quit, launch and ready floors: n no-change launches; each is quit idle with one SIGTERM, as reload's quit."""
        for k in range(n):
            label = "floor%d" % (k + 1)
            p, outp, pid = self.idle_instance(label)
            sent = now_ms()
            os.kill(pid, signal.SIGTERM)
            gone = wait_exit(pid, 60)
            if gone is None:
                raise RuntimeError("floor %s: app %d did not quit in 60 s" % (label, pid))
            row = self.finish_launch(label, p, outp)
            launch, ready = self.launch_ready(row, label)
            self.floors["quit"].append(round(gone - sent, 1))
            self.floors["launch"].append(round(launch, 1))
            self.floors["ready"].append(round(ready, 1))
            log(label, "quit", round(gone - sent), "launch", round(launch), "ready", round(ready))

    def run_rounds(self, n):
        old_p, old_out, old_pid = self.idle_instance("old")
        pending = None
        for k in range(1, n + 1):
            label = "r%d" % k
            exit_box = {}
            waiter = threading.Thread(target=lambda: exit_box.update(t=wait_exit(old_pid, 2400)), daemon=True)
            waiter.start()
            t0 = now_ms()
            self.set_edit(label)
            reload_pid, r0, r1, build_log = self.reload(label)
            waiter.join(5)
            old_exit = exit_box.get("t")
            if old_exit is None:
                raise RuntimeError("round %s: the old app %d was still running after reload.sh" % (label, old_pid))
            if pending is None:
                self.finish_launch("old", old_p, old_out)  # the instance round 1 quits: its own launch is not a round
            else:
                self.close_round(pending, self.finish_launch(pending["label"], old_p, old_out))
            # Only reload.sh's own tree: a compile anywhere else on the Mac (another build, a leftover swift-frontend)
            # counted as this round's compile and, first in sweep's order, hid its link and sign. Step 36e026a1's r1 and
            # r3 logged 163 s and 81 s of compile with no link or sign: 316 and 3 swift-frontends with no owner under
            # reload.sh, while the build log held its usual 97 tasks (3 SwiftCompile CmuxNextApp).
            seen = self.watch.between(r0, r1)
            procs = descendants(seen, reload_pid)
            mine = set((r["pid"], r["start"]) for r in procs)
            stray = [r for r in seen if (r["pid"], r["start"]) not in mine]
            if stray:
                log(label, "outside reload.sh (not in its stages)", dict((c, round(v)) for c, v in
                                                                         sweep(classify(stray), r0, r1).items()))
            signs = [e for c, _, e in classify(procs) if c == "sign" and e <= old_exit]
            span = quit_span(procs, reload_pid, old_exit, max(signs) if signs else r0 + 2000)
            if span is None:
                raise RuntimeError("round %s: no quit waiter under reload.sh at the old app's exit" % label)
            spans = classify(procs) + [("quit", span[0], span[1])]
            build = sweep(spans, t0, r1)
            gaps = uncovered_by_process(procs, spans, r0, r1, reload_pid)
            busy, idle, wall = uncovered_cpu(procs, spans, r0, r1, reload_pid)
            owners = compile_by_owner(procs, t0, r1)
            census = build_log_census(build_log)
            log(label, "compile by owner", owners, "build log", census["task_total"], "tasks", census["tasks"],
                "script phases", census["script_phases"])
            p, outp, request, pid = self.launch(label, 3600)
            pending = {"label": label, "t0": t0, "reload": [r0, r1], "build": build, "request": request,
                       "build_log": build_log, "procs": len(procs), "gaps": gaps, "owners": owners, "census": census,
                       "busy": busy, "idle": idle, "wall": wall}
            time.sleep(IDLE_S)
            if not alive(pid):
                raise RuntimeError("round %s: relaunched app %d ended by itself" % (label, pid))
            self.hold_front(label)
            old_p, old_out, old_pid = p, outp, pid
            log(label, "reload", round(r1 - r0), dict((c, round(v)) for c, v in build.items()), "uncovered", gaps)
            log(label, "uncovered wall", round(wall), "idle", round(idle), "cpu by process", busy)
        os.kill(old_pid, signal.SIGTERM)
        if wait_exit(old_pid, 60) is None:
            raise RuntimeError("last relaunched app %d did not quit in 60 s" % old_pid)
        self.close_round(pending, self.finish_launch(pending["label"], old_p, old_out))

    def close_round(self, pending, row):
        label = pending["label"]
        if ("app.dlc_edit_%s" % label) not in (row.get("marks") or {}):
            raise RuntimeError("round %s: the relaunched app has no app.dlc_edit_%s mark, so it is not the new binary"
                               % (label, label))
        window, ready = self.launch_ready(row, label)
        start = row["start_epoch_ms"]
        echo_at = start + window + ready
        e2e = echo_at - pending["t0"]
        stages = dict((c, round(v, 1)) for c, v in pending["build"].items())
        stages["launch"] = round(window, 1)
        stages["ready"] = round(ready, 1)
        stages["unattributed"] = round(e2e - sum(stages[s] for s in STAGES), 1)
        self.rounds.append({"end_to_end_ms": round(e2e, 1), "stages_ms": stages, "detail": {
            "reload_sh_ms": round(pending["reload"][1] - pending["reload"][0], 1),
            "edit_to_reload_ms": round(pending["reload"][0] - pending["t0"], 1),
            "reload_end_to_open_request_ms": round(pending["request"] - pending["reload"][1], 1),
            "open_request_to_process_start_ms": round(start - pending["request"], 1),
            "finished_launching_ms": row.get("finished_launching"), "first_window_frame_committed_ms":
                (row.get("marks") or {}).get("first_window_frame_committed"),
            "terminal_input_accepted_ms": (row.get("marks") or {}).get("terminal_input_accepted"),
            "processes_sampled": pending["procs"], "reload_uncovered_by_process_ms": pending["gaps"],
            "compile_by_owner_ms": pending["owners"], "build_log_census": pending["census"],
            "reload_uncovered_ms": pending["wall"], "reload_uncovered_idle_ms": pending["idle"],
            "reload_uncovered_cpu_ms": pending["busy"]}})
        log(label, "end_to_end", round(e2e), stages)

    def run_floors_build(self, n):
        tmp = tempfile.mkdtemp(prefix="dlc-floor.", dir=os.environ.get("TMPDIR") or None)
        suffix = "/CmuxNextApp/AppDelegate.swift"
        logs = [os.path.join(self.out, "logs", "build-r%d.log" % k) for k in range(1, len(self.rounds) + 1)]
        text = next((open(p, errors="replace").read() for p in logs if os.path.exists(p)
                     and frontend_command(open(p, errors="replace").read(), suffix)[0]), "")
        argv, cwd = frontend_command(text, suffix)
        source = "the build log's swift-frontend command"
        if not argv:
            # Xcode 26.6 logs no frontend command; its driver line plans the same compile.
            text = next((open(p, errors="replace").read() for p in logs if os.path.exists(p)
                         and driver_command(open(p, errors="replace").read(), suffix)[0]), "")
            dargv, dcwd = driver_command(text, suffix)
            if not dargv:
                raise RuntimeError("compile floor: no swift-frontend or builtin-SwiftDriver command for AppDelegate.swift "
                                   "in the round build logs (%s)" % log_census(logs, suffix))
            argv, cwd = driver_replay(dargv, dcwd, suffix, tmp)
            source = "its module's builtin-SwiftDriver command replayed with -driver-print-jobs"
        self.notes.append("compile floor: AppDelegate.swift's swift-frontend job from %s" % source)
        cmd = remap_frontend(argv, suffix, tmp)
        for _ in range(n):
            self.floors["compile"].append(round(timed(cmd, cwd), 1))
        links = link_commands(text)
        if not links:
            raise RuntimeError("link floor: no Ld command in the round build log (%d lines starting Ld)"
                               % sum(l.startswith("Ld") for l in text.splitlines()))
        for _ in range(n):
            self.floors["link"].append(round(sum(timed(remap_link(a, tmp, k), c) for k, (a, c) in enumerate(links)), 1))
        self.notes.append("link floor: %d Ld command(s) from round 1's build log rerun unchanged, outputs in a temp dir: %s"
                          % (len(links), "; ".join(os.path.basename(a[a.index("-o") + 1]) for a, _ in links)))
        clone = os.path.join(tmp, "sign.app")
        subprocess.run(["cp", "-cR", self.app, clone], check=True)
        ident = os.environ.get("CMUX_DEV_SIGN_IDENTITY") or "-"
        for _ in range(n):
            self.floors["sign"].append(round(timed(["/usr/bin/codesign", "--force", "--sign", ident, "--timestamp=none",
                                                    "--generate-entitlement-der", clone]), 1))
        log("build floors", dict((s, self.floors[s]) for s in ("compile", "link", "sign")))

    def cleanup(self):
        """Ends what this run started: launch-ready probes, then the tagged app's own processes (its daemons a
        Keep Sessions quit leaves), by pid: only processes running from this run's app bundle, started after this
        run began."""
        for p in self.launches:
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(10)
                except subprocess.TimeoutExpired:
                    p.kill()
        if self.app and self.watch.is_alive():
            self.watch.sweep()
            with self.watch.lock:
                mine = [r for r in self.watch.procs.values() if r["end"] is None and r["start"] >= self.started
                        and r["path"].startswith(self.app + "/")]
            for r in mine:
                log("ending pid", r["pid"], r["path"])
                try:
                    os.kill(r["pid"], signal.SIGTERM)
                except (ProcessLookupError, PermissionError):
                    pass
        self.watch.stop_flag = True


def p50(values):
    return round(statistics.median(values), 1) if values else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out")
    ap.add_argument("--rounds", type=int, default=5)
    ap.add_argument("--repo", default=os.getcwd())
    ap.add_argument("--edit")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    if args.self_test:
        return self_test()
    commit = subprocess.run(["git", "rev-parse", "HEAD"], cwd=args.repo, capture_output=True, text=True).stdout.strip()
    doc = {"schema": "dev-loop-ceiling/loop/v1", "loop": "startup_loop", "commit": commit or None,
           "host": socket.gethostname().split(".")[0],
           "measured_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
           "target": "cmux NEXT tagged Debug app: scripts/reload.sh --tag %s --no-global-cli-links, one-line edit of %s, "
                     "relaunch through scripts/measure/launch-ready.swift type" % (TAG, args.edit),
           "error": None, "rounds": [], "floors_ms": {}, "graph": GRAPH, "notes": []}
    loop = None
    try:
        loop = Loop(args)
        loop.prepare()
        loop.settle_session()
        loop.run_floors_launch(args.rounds)
        loop.run_rounds(args.rounds)
        loop.restore()
        loop.run_floors_build(args.rounds)
    except Exception as error:
        doc["error"] = "%s: %s" % (type(error).__name__, error)
        log("error:", doc["error"])
    finally:
        if loop is not None:
            loop.restore()
            loop.cleanup()
    if loop is not None:
        doc["rounds"], doc["floors_ms"] = loop.rounds, dict((s, v) for s, v in loop.floors.items())
        doc["notes"] = loop.notes
        doc["front_tab"], doc["front_drift"] = loop.front_tab, loop.front_drift
    doc["notes"] += notes(args.rounds)
    if doc["error"] is None:
        short = [s for s in STAGES if len(doc["floors_ms"].get(s, [])) < args.rounds]
        if len(doc["rounds"]) < args.rounds or short:
            doc["error"] = "incomplete: %d rounds, floors short for %s" % (len(doc["rounds"]), short)
    if doc["rounds"]:
        doc["summary_p50_ms"] = {"end_to_end": p50([r["end_to_end_ms"] for r in doc["rounds"]]),
                                 "stages": dict((s, p50([r["stages_ms"][s] for r in doc["rounds"]])) for s in STAGES + ["unattributed"]),
                                 "floors": dict((s, p50(v)) for s, v in doc["floors_ms"].items())}
        names = set(k for r in doc["rounds"] for k in r["detail"].get("reload_uncovered_by_process_ms", {}))
        doc["summary_p50_ms"]["reload_uncovered_by_process"] = dict(sorted(
            ((k, p50([r["detail"].get("reload_uncovered_by_process_ms", {}).get(k, 0.0) for r in doc["rounds"]])) for k in names),
            key=lambda kv: -kv[1]))
        busy = set(k for r in doc["rounds"] for k in r["detail"].get("reload_uncovered_cpu_ms", {}))
        doc["summary_p50_ms"]["reload_uncovered_cpu"] = dict(sorted(
            ((k, p50([r["detail"].get("reload_uncovered_cpu_ms", {}).get(k, 0.0) for r in doc["rounds"]])) for k in busy),
            key=lambda kv: -kv[1]))
        for key in ("reload_uncovered", "reload_uncovered_idle"):
            values = [r["detail"][key + "_ms"] for r in doc["rounds"] if key + "_ms" in r["detail"]]
            if values:
                doc["summary_p50_ms"][key] = p50(values)
        owners = set(k for r in doc["rounds"] for k in r["detail"].get("compile_by_owner_ms", {}))
        doc["summary_p50_ms"]["compile_by_owner"] = dict(sorted(
            ((k, p50([r["detail"].get("compile_by_owner_ms", {}).get(k, 0.0) for r in doc["rounds"]])) for k in owners),
            key=lambda kv: -kv[1])[:12])
        doc["summary_p50_ms"]["build_log_census_last_round"] = doc["rounds"][-1]["detail"].get("build_log_census")
    with open(os.path.join(args.out, "startup_loop.json"), "w") as f:
        json.dump(doc, f, indent=1)
    print(json.dumps(doc.get("summary_p50_ms", {})))
    return 0 if doc["error"] is None else 1


def notes(n):
    return [
        "Round: T0 just before the one-line edit (a DebugTimings.markLaunch(\"app.dlc_edit_rK\") line after the "
        "did_finish_launching_end defer in CmuxNextApp/AppDelegate.swift); scripts/reload.sh --tag %s --no-global-cli-links "
        "(no --launch: it builds, signs, quits the running tagged app and swaps the bundle); then launch-ready.swift "
        "(startup-tti's harness, mode type, CMUX_NEXT_LAUNCH_TYPE_PROBE=1) opens the new bundle through LaunchServices. "
        "The round ends at the app's terminal_echo mark (the typed key's echo from the restored terminal). The "
        "relaunched app must carry the round's app.dlc_edit_rK mark, or the round fails." % TAG,
        "Before the rounds: one untimed warm reload.sh build, and a priming launch where launch-ready-seed.py leaves "
        "one workspace's terminal in front (launch-ready.sh front=tab), so every launch restores a terminal.",
        "Stages compile/link/sign/quit: a libproc process table sampled every 10 ms while reload.sh runs. compile: "
        "swift-frontend/swiftc/swift-driver and clang without an ld child; link: ld and its clang driver; sign: every "
        "codesign (Xcode's CodeSign tasks and reload.sh's own re-sign of the tagged bundle); quit: from reload's quit "
        "waiter (the python3 child cmux_stop_app_instances forks right after its SIGTERM) to the old app's exit "
        "(kill(pid,0) every 2 ms). Overlaps count once, for the first of compile, link, sign, quit. Processes under "
        "10 ms can be missed; their time is unattributed.",
        "launch: process start (sysctl p_starttime) to the first on-screen window (CGWindowList), ready: that window to "
        "terminal_echo, both from launch-ready's LR-RUN. LaunchServices' open request to process start, xcodebuild's "
        "own planning, reload.sh's script work (bundle clone, plist, xattr, bundle checks, mv) are unattributed; each "
        "round's detail keeps reload_sh_ms, reload_end_to_open_request_ms and open_request_to_process_start_ms.",
        "Floors: compile = round 1's swift-frontend command for AppDelegate.swift from the xcodebuild log (Xcode 26.6 "
        "logs none: its module's builtin-SwiftDriver line rerun with -driver-print-jobs, one file per job), its one "
        "primary file kept, outputs in a temp dir, rerun %d times against the built module; link = the round's Ld "
        "command(s) rerun with no change, outputs in a temp dir; sign = codesign of an APFS clone of the unchanged "
        "tagged bundle with reload.sh's flags; quit = SIGTERM to an idle instance (%d s after launch) to its exit; "
        "launch and ready = the same no-change launches of the built app (launch-ready type), %d each." % (n, IDLE_S, n),
        "graph: quit depends on nothing (the old instance could quit while the build runs; reload.sh runs it after "
        "the sign), launch on sign and quit, ready on launch.",
        "GUI: the step needs a console session (launch-ready opens the app through LaunchServices and reads "
        "CGWindowList); it runs with cmux-ci run --display, and launch-ready through scripts/ci/frame-pacing/console-session.sh.",
        "Path: the brief names scripts/measure/dev-loop/startup_loop.sh for every dev-loop-ceiling loop; "
        "scripts/measure/README.md's registered-bench rule is not followed for that reason.",
    ]


def self_test():
    spans = [("compile", 0, 100), ("link", 90, 150), ("sign", 140, 160), ("quit", 170, 200)]
    got = sweep(spans, 0, 210)
    assert got == {"compile": 100, "link": 50, "sign": 10, "quit": 30}, got
    linked = classify([
        {"pid": 1, "ppid": 0, "path": "/X/swiftc", "name": "swiftc", "start": 0, "end": 50},
        {"pid": 2, "ppid": 1, "path": "/X/ld", "name": "ld", "start": 5, "end": 45},
        {"pid": 3, "ppid": 0, "path": "/X/swiftc", "name": "swiftc", "start": 60, "end": 90},
        {"pid": 4, "ppid": 3, "path": "/X/swift-frontend", "name": "swift-frontend", "start": 61, "end": 89},
    ])
    assert linked == [("link", 0, 50), ("link", 5, 45), ("compile", 60, 90), ("compile", 61, 89)], linked
    procs = [
        {"pid": 1, "ppid": 0, "path": "/X/SWBBuildService", "name": "SWBBuildService", "start": 0, "end": 300},
        {"pid": 2, "ppid": 1, "path": "/X/swift-frontend", "name": "swift-frontend", "start": 10, "end": 60},
        {"pid": 3, "ppid": 1, "path": "/bin/bash", "name": "bash", "start": 50, "end": 200,
         "script": "cmux-next/bundle-server-helper.sh"},
        {"pid": 4, "ppid": 3, "path": "/X/swiftc", "name": "swiftc", "start": 70, "end": 150},
        {"pid": 5, "ppid": 4, "path": "/X/swift-frontend", "name": "swift-frontend", "start": 80, "end": 140},
        {"pid": 6, "ppid": 1, "path": "/X/clang", "name": "clang", "start": 200, "end": 250},
        {"pid": 7, "ppid": 6, "path": "/X/ld", "name": "ld", "start": 210, "end": 240},
    ]
    got = compile_by_owner(procs, 0, 300)
    assert got == {"swiftc @ bash:cmux-next/bundle-server-helper.sh<SWBBuildService (x1)": 20.0,
                   "swift-frontend @ bash:cmux-next/bundle-server-helper.sh<SWBBuildService (x1)": 60.0,
                   "swift-frontend @ SWBBuildService (x1)": 50.0}, got
    assert script_of(["/bin/bash", "-e", "/r/scripts/cmux-next/bundle-server-helper.sh"]) == "cmux-next/bundle-server-helper.sh"
    assert script_of(["/bin/sh", "-c", "/d/Script-1.sh"]) == "-c d/Script-1.sh"
    census = build_log_census("\n".join([
        "SwiftCompile normal arm64 Compiling\\ AppDelegate.swift /r/A.swift (in target 'CmuxNextApp' from project 'CmuxNext')",
        "SwiftCompile normal arm64 Compiling\\ B.swift /r/B.swift (in target 'CmuxNextApp' from project 'CmuxNext')",
        "SwiftEmitModule normal arm64 Emitting\\ module\\ for\\ CmuxNextApp (in target 'CmuxNextApp' from project 'CmuxNext')",
        "PhaseScriptExecution Bundle\\ server\\ helper /d/Script-1.sh (in target 'cmux' from project 'cmux')",
        "    cd /r",
    ]))
    assert census["tasks"] == {"SwiftCompile CmuxNextApp": 2, "SwiftEmitModule CmuxNextApp": 1,
                               "PhaseScriptExecution cmux": 1}, census
    assert census["script_phases"] == {"Bundle server helper": 1} and census["task_total"] == 4, census
    log_text = "\n".join([
        "SwiftCompile normal arm64 /r/Sources/CmuxNextApp/AppDelegate.swift (in target 'CmuxNextApp')",
        "    cd /r/Packages",
        "    builtin-swiftTaskExecution -- /X/swift-frontend -frontend -c /r/A.swift /r/Sources/CmuxNextApp/AppDelegate.swift "
        "-primary-file /r/A.swift -primary-file /r/Sources/CmuxNextApp/AppDelegate.swift -o /d/A.o -o /d/AppDelegate.o "
        "-index-store-path /d/Index -module-name CmuxNextApp",
        "",
        "Ld /d/cmux\\ DEV.app/Contents/MacOS/cmux\\ DEV normal (in target 'cmux')",
        "    cd /r",
        "    /X/clang -Xlinker -dependency_info -Xlinker /d/dep.dat -o /d/cmux\\ DEV.app/Contents/MacOS/cmux\\ DEV /d/a.o",
        "",
    ])
    argv, cwd = frontend_command(log_text, "/CmuxNextApp/AppDelegate.swift")
    assert cwd == "/r/Packages" and argv[0] == "/X/swift-frontend", (argv, cwd)
    bare = log_text.replace("builtin-swiftTaskExecution -- ", "")
    assert frontend_command(bare, "/CmuxNextApp/AppDelegate.swift") == (argv, cwd), "a bare swift-frontend line"
    assert frontend_command(log_text, "/CmuxNextApp/Other.swift") == (None, None)
    cmd = remap_frontend(argv, "/CmuxNextApp/AppDelegate.swift", "/t")
    assert cmd.count("-primary-file") == 1 and cmd[cmd.index("-o") + 1] == "/t/floor.o" and cmd.count("-o") == 1, cmd
    assert cmd[cmd.index("-index-store-path") + 1] == "/t/Index", cmd
    with tempfile.TemporaryDirectory() as d:
        fl = os.path.join(d, "CmuxNextApp.SwiftFileList")
        open(fl, "w").write("/r/Sources/CmuxNextApp/A.swift\n/r/Sources/CmuxNextApp/AppDelegate.swift\n")
        swb = "\n".join([
            "SwiftDriver CmuxNextCore normal arm64 com.apple.xcode.tools.swift.compiler (in target 'CmuxNextCore')",
            "    cd /r/Packages",
            "    builtin-SwiftDriver -- /X/swiftc -module-name CmuxNextCore @/nowhere/CmuxNextCore.SwiftFileList",
            "SwiftDriver CmuxNextApp normal arm64 com.apple.xcode.tools.swift.compiler (in target 'CmuxNextApp')",
            "    cd /r/Packages/macOS/CmuxNext",
            "    builtin-SwiftDriver -- /X/swiftc -module-name CmuxNextApp -incremental -enable-batch-mode "
            "-parseable-output -Onone @%s -output-file-map /d/ofm.json" % fl,
            "    builtin-Swift-Compilation -- /X/swiftc -module-name CmuxNextApp @%s" % fl,
            "SwiftCompile normal arm64 Compiling\\ AppDelegate.swift /r/Sources/CmuxNextApp/AppDelegate.swift (in target 'CmuxNextApp')",
        ])
        assert frontend_command(swb, "/CmuxNextApp/AppDelegate.swift") == (None, None)
        dargv, dcwd = driver_command(swb, "/CmuxNextApp/AppDelegate.swift")
        assert dcwd == "/r/Packages/macOS/CmuxNext" and dargv[:3] == ["/X/swiftc", "-module-name", "CmuxNextApp"], dargv
        assert driver_command(swb.replace(fl, "/gone/CmuxNextApp.SwiftFileList"), "/CmuxNextApp/AppDelegate.swift")[0]
        assert driver_command(swb, "/CmuxNextApp/Nope.swift") == (None, None)
        seen = {}

        class P:
            returncode = 0
            stderr = ""
            stdout = ("/X/swift-frontend -frontend -c -primary-file /r/Sources/CmuxNextApp/A.swift /r/Sources/CmuxNextApp/AppDelegate.swift -o /d/A.o\n"
                      "/X/swift-frontend -frontend -c /r/Sources/CmuxNextApp/A.swift -primary-file /r/Sources/CmuxNextApp/AppDelegate.swift -o /d/AppDelegate.o\n")

        def fake(cmd, **kw):
            seen["cmd"], seen["kw"] = cmd, kw
            return P()
        jobs, jcwd = driver_replay(dargv, dcwd, "/CmuxNextApp/AppDelegate.swift", "/t", run=fake)
        assert jobs[-1] == "/d/AppDelegate.o" and jcwd == dcwd, jobs
        c = seen["cmd"]
        assert c[0] == "/X/swiftc" and "-incremental" not in c and "-enable-batch-mode" not in c and "-parseable-output" not in c \
            and c[-1] == "-driver-print-jobs" and "-disable-batch-mode" in c and "-save-temps" in c and "-Onone" in c, c
        P.stdout = ""
        try:
            driver_replay(dargv, dcwd, "/CmuxNextApp/AppDelegate.swift", "/t", run=fake)
            raise AssertionError("no job must raise")
        except RuntimeError as e:
            assert "printed no swift-frontend job" in str(e), e
    links = link_commands(log_text)
    assert len(links) == 1 and links[0][1] == "/r", links
    l = remap_link(links[0][0], "/t", 0)
    assert l[l.index("-o") + 1] == "/t/floor-link-0" and "/t/dependency_info-0.dat" in l, l
    procs = [{"pid": 10, "ppid": 1, "path": "/bin/bash", "name": "bash", "start": 0, "end": None},
             {"pid": 11, "ppid": 10, "path": "/usr/bin/python3", "name": "python3", "start": 5, "end": 30},
             {"pid": 12, "ppid": 10, "path": "/usr/bin/python3", "name": "python3", "start": 50, "end": 80},
             {"pid": 13, "ppid": 10, "path": "/usr/bin/codesign", "name": "codesign", "start": 31, "end": 45}]
    assert quit_span(procs, 10, 78, 45) == (50, 78)
    assert quit_span(procs, 10, 78, 60) is None
    assert classify(procs) == [("sign", 31, 45)]
    stray = [{"pid": 90, "ppid": 1, "path": "/x/swift-frontend", "name": "swift-frontend", "start": 0, "end": 100}]
    assert classify(descendants(procs + stray, 10)) == [("sign", 31, 45)]
    got = uncovered_by_process(procs, [("sign", 31, 45)], 0, 100, 10)
    assert got == {"python3": 55.0, "(none)": 31.0}, got
    procs[1]["argv"] = ["/usr/bin/python3", "-I", "/r/scripts/ci/nightly_version.py", "next-base"]
    procs[2]["argv"] = ["/usr/bin/python3", "-c", "import json"]
    got = uncovered_by_process(procs, [("sign", 31, 45)], 0, 100, 10)
    assert got == {"python3 nightly_version.py": 25.0, "python3 -c": 30.0, "(none)": 31.0}, got
    watcher = [{"pid": 20, "ppid": 10, "path": "/bin/sleep", "name": "sleep", "start": 6, "end": 11},
               {"pid": 21, "ppid": 10, "path": "/bin/sleep", "name": "sleep", "start": 82, "end": 87}]
    got = uncovered_by_process(procs + watcher, [("sign", 31, 45)], 0, 100, 10)
    assert got == {"python3 nightly_version.py": 25.0, "python3 -c": 30.0, "(none)": 26.0, "sleep": 5.0}, got
    # uncovered_cpu: a lingering idle helper started last gets no CPU; the busy one gets its CPU; quiet bins are idle.
    cpu_procs = [{"pid": 30, "ppid": 10, "path": "/bin/worker", "name": "worker", "start": 0, "end": 1000,
                  "cpu": [(0, 0.0), (500, 450.0), (1000, 450.0)]},
                 {"pid": 31, "ppid": 10, "path": "/bin/lingers", "name": "lingers", "start": 100, "end": None,
                  "cpu": [(100, 0.0), (1000, 1.0)]},
                 {"pid": 32, "ppid": 99, "path": "/bin/other", "name": "other", "start": 0, "end": None,
                  "cpu": [(0, 0.0), (1000, 900.0)]}]
    busy, idle, wall = uncovered_cpu(cpu_procs, [("sign", 200, 300)], 0, 1000, 10)
    tool_procs = [{"pid": 10, "ppid": 1, "path": "/X/reload.sh", "name": "reload.sh", "start": 0, "end": 1000},
                  {"pid": 11, "ppid": 10, "path": "/bin/bash", "name": "bash", "start": 0, "end": 1000,
                   "argv": ["bash", "/r/scripts/live-code/lib/two-pass.sh"], "cpu": [(0, 0.0), (1000, 10.0)]},
                  {"pid": 12, "ppid": 11, "path": "/usr/bin/grep", "name": "grep", "start": 0, "end": 1000,
                   "cpu": [(0, 0.0), (1000, 400.0)]}]
    assert uncovered_cpu(tool_procs, [], 0, 1000, 10)[0].get("grep < bash two-pass.sh") == 400.0, \
        uncovered_cpu(tool_procs, [], 0, 1000, 10)
    assert wall == 900.0, wall
    assert busy == {"worker": 360.0, "lingers": 0.9}, busy
    assert idle == 500.0, idle  # 500..1000: worker used nothing, lingers 0.1 ms per 100 ms
    assert process_label({"path": "/usr/bin/git", "argv": ["git", "-C", "/r", "status"]}) == "git status"
    assert process_label({"path": "/opt/homebrew/bin/bash", "argv": ["bash", "/r/scripts/ensure-ghosttykit.sh"]}) \
        == "bash ensure-ghosttykit.sh"
    raw = (2).to_bytes(4, "little") + b"/bin/bash\0\0\0bash\0/r/x.sh\0HOME=/h\0"
    assert parse_procargs(raw) == ["bash", "/r/x.sh"], parse_procargs(raw)
    excerpt = ("/r/Sources/A.swift:35:10: error: cannot find 'x' in scope\n"
               "35 |     static func newWorkspaceFailed(_ name: String, _ error: Error) -> String {\n"
               "   |          `- error: cannot find 'x' in scope\n"
               "120 | private nonisolated func controlError(_ error: Error) -> ControlError {\n"
               "error: unable to spawn process\n")
    got = failure_lines(excerpt)
    assert got.startswith("3 error line(s): /r/Sources/A.swift:35:10: error: cannot find") and "controlError" not in got \
        and "newWorkspaceFailed" not in got and "error: unable to spawn process" in got, got
    got = failure_lines("note\n** BUILD FAILED **\n\nThe following build commands failed:\n\tCodeSign /x/cmux.app\n(1 failure)\n")
    assert got.startswith("failed: ** BUILD FAILED ** | The following build commands failed: | CodeSign /x/cmux.app"), got
    app_out = "==> reload succeeded in 9s\n\nApp path:\n  /d/Build/Products/Debug/cmux DEV dlc-startup.app\n"
    assert re.findall(r"^App path:[ \t]*\n[ \t]*(\S.*\.app)[ \t]*$", app_out, re.M) == ["/d/Build/Products/Debug/cmux DEV dlc-startup.app"]
    print("self-test ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
