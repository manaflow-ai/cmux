#!/usr/bin/env python3
"""Capture the Mac DEV Release compile's build rules for the fleet whole-app build (its REF).

The fleet build of the cmux NEXT DEV app plans its Swift compiles and links from the
recorded rules of one real Mac build of the same shape (the REF): the SwiftDriver lines,
Swift Build's build description and the planning files. Until 2026-10-26 the only REF was
assembled by hand from an old nightly build, so the fleet path stopped as soon as
Package.resolved moved. This records a REF from the per-landing DEV compile itself, at its
own paths, when the inputs that change build lines have no capture yet.

  hybrid_ref_capture.py key REPO
      Prints the REF key: sha256 over Package.resolved, every file of cmux.xcodeproj but
      xcuserdata, the macOS xcconfigs, the local package manifests, the compile recipe
      (KEY_PATHS), the DEV build settings (HYBRID_REF_SETTINGS: the
      compile step's CMUX_NEXT_*) and the toolchain (xcodebuild -version, the SDK build). Most landings share one.

  hybrid_ref_capture.py capture --log LOG --workspace WS --derived-data DD --sha SHA
                                --key KEY --run-id N --out DIR [--lane L] [--upload]
                                [--read-workspace SNAP_WS --read-derived-data SNAP_DD]
      Checks that the log (a build with EMIT_FRONTEND_COMMAND_LINES=YES) has a frontend
      compile line for the module of every SwiftDriver task; a module without one makes the
      capture incomplete (manifest "complete": false, "missing": [...]) and nothing is
      uploaded. A complete capture packs the log, XCBuildData, DerivedData without objects
      or the compilation cache, the workspace without .git or build output, and the
      committed Package.resolved, splits each pack under PART_BYTES, and with --upload puts
      every part in the build fleet's private store (cmux-ci artifact-put --lane L). WS and
      DD are the build's paths (the REF's); the files come from the --read-* snapshot of
      them, cloned while the build still held its host lock (compile-dev-release.sh). It
      writes DIR/manifest.json: names, sizes and sha256 only, never file contents, since the
      manifest goes to this public repository's Actions artifacts.
      With --upload it runs inside the job's time (job_budget): it starts only while the job is
      under LATEST_START_S old, and stops packing or uploading at its deadline. The manifest
      is written before the packs and again after each stage, "complete": false until every
      part is in the store, so a step killed or stopped mid-way still leaves a manifest the
      workflow uploads as hybrid-ref-capture-incomplete-KEY. The uploads run CMUX_CI_NO_UPDATE=1
      (no client self-update inside the step) and each has its own timeout.

  hybrid_ref_capture.py have --key KEY --repo OWNER/NAME [--budget SECONDS]
      Prints complete=N, the hybrid-ref-capture-KEY artifacts that are unexpired and under 13
      days old (a capture counts while its packs are readable in the store; the manifest
      expires after 7 days, the bound on every upload, so that is the window in practice), and
      recent_incomplete=M, the hybrid-ref-capture-incomplete-KEY ones under a day old (a key
      whose capture comes out incomplete is compiled for it again once a day, not on every
      landing). A rate limit (403 or 429 that says so) waits for its Retry-After or reset,
      other transient failures back off, and once the next wait would pass --budget (default
      600 s, both lookups) it exits 1 with the last error, so the caller never reads "no
      answer" as "a capture exists" (GH_TOKEN: the job's token, then GH_TOKEN_SPARES).
"""
from __future__ import annotations
import os as _jd_os, sys as _jd_sys  # noqa: E402
_jd_sys.path.append(_jd_os.path.join(_jd_os.path.dirname(_jd_os.path.abspath(__file__)), '../ci'))
try:  # JOB_END_EPOCH: no rate-limit wait sleeps past the job's deadline
    import job_deadline  # noqa: E402
except ImportError:  # a sparse or one-file checkout without the sibling: the same check, inline
    class job_deadline:  # noqa: N801
        _real = __import__("time").sleep

        @staticmethod
        def sleep(want, what="a GitHub API call", *, reset_at=None, sleep=None, **_kw):
            import time as t
            fn = sleep or t.sleep
            end = int(float(_jd_os.environ.get("JOB_END_EPOCH") or 0))
            if fn is job_deadline._real and end and t.time() + want > end - 90:
                until = t.strftime("%H:%MZ", t.gmtime(reset_at or t.time() + want))
                print(f"::error title=GitHub rate limit::{what}: rate-limited until {until}; not waiting {int(want)}s: "
                      f"the job ends first (JOB_END_EPOCH). Rerun after {until}.", flush=True)
                raise SystemExit(1)
            fn(want)

import argparse
import gzip
import hashlib
import io
import json
import os
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

SCHEMA = 1
# cmux-ci artifact-put takes at most 512 MiB a file.
PART_BYTES = 480 * 1024 * 1024
RESOLVED = "cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
# What sets a build line: the project, the macOS xcconfigs, the local package manifests (a target or
# dependency added there changes the plan) and the compile recipe with its hardcoded settings.
KEY_PATHS = ("cmux.xcodeproj", "*.xcconfig", "Packages/macOS/**/Package.swift", "Packages/Shared/**/Package.swift",
             "vendor/**/Package.swift", "scripts/cmux-next/check-cmux-scheme-compile.sh",
             "scripts/cmux-next/compile-dev-release.sh", "scripts/cmux-next/lib/compilation-cache.sh")
KEY_SKIP = re.compile(r"(^|/)xcuserdata/|^ios/")
# The compile step's settings that change a build line (check-cmux-scheme-compile.sh reads them);
# the capture steps get them as HYBRID_REF_SETTINGS.
SETTINGS = ("CMUX_NEXT_CONFIGURATION", "CMUX_NEXT_PRODUCT_NAME", "CMUX_NEXT_BUNDLE_ID",
            "CMUX_NEXT_CODE_SIGN_ENTITLEMENTS", "CMUX_NEXT_AUTH_CALLBACK_SCHEME",
            "CMUX_NEXT_BROWSER_DATA_IMPORT", "CMUX_NEXT_SWIFT_COMPILATION_MODE", "CMUX_NEXT_TUI_MODE")
# check-cmux-scheme-compile.sh writes this file for a compiled-out browser-data import and
# restores it after the build; the REF needs the tree the compiler read.
BROWSER_SOURCES = "Packages/macOS/CmuxNext/Sources/CmuxNextBrowserImport/Resources/browser-sources.json"
BROWSER_SOURCES_COMPILED_OUT = "scripts/cmux-next/lib/browser-sources-compiled-out.json"
WS_EXCLUDE = re.compile(r"(^|/)(\.git|target|node_modules|\.build|DerivedData)(/|$)")
DD_EXCLUDE = re.compile(r"(^|/)(\.git|CompilationCache\.noindex|Logs|SourcePackages/repositories)(/|$)"
                        r"|\.(o|app|dSYM)(/|$)|(^|/)Chromium Embedded Framework\.framework(/|$)")
DRIVER = re.compile(r"^SwiftDriver (\S+) normal (\S+) ")
# The capture's time, inside cmux-scheme-compile's 60-minute limit (docs/ci/cmux-next-workflow-notes/
# 2026-11-26-ref-capture-bound.md). Run 45845663445 reached the capture at job minute 21.5, packed in under
# 2 minutes and was still uploading when the old 8-minute step limit killed it (the job's own artifact upload
# on that runner moved 236 MB in 80 s, about 3 MB/s).
JOB_LIMIT_S = 60 * 60
# A capture starts only while the job is younger than this ...
LATEST_START_S = 30 * 60
# ... and stops by STEP_BUDGET_S after it starts: the step's timeout-minutes (18) less 2 minutes to write
# the manifest; LATEST_START_S + 18 + the manifest upload (2) leaves the job 10 minutes.
STEP_BUDGET_S = 16 * 60
UPLOAD_WORKERS = 3
# The jobs read is only a fallback for the job's start (the runner's worker process and the decide step come
# first); one try, this long, so an exhausted API quota costs seconds, not the capture.
JOBS_READ_TIMEOUT_S = 15


def settings(environ=os.environ) -> dict[str, str]:
    """HYBRID_REF_SETTINGS (NAME=VALUE lines: the compile step's SETTINGS); a name it lacks is empty."""
    given = {}
    for line in environ.get("HYBRID_REF_SETTINGS", "").splitlines():
        name, sep, value = line.strip().partition("=")
        if sep:
            given[name] = value
    unknown = sorted(set(given) - set(SETTINGS))
    if unknown:
        raise SystemExit(f"hybrid_ref_capture: HYBRID_REF_SETTINGS names unknown settings: {', '.join(unknown)}")
    return {name: given.get(name, "") for name in SETTINGS}


def xcode_version(text: str) -> str:
    """'Xcode 26.6' and 'Build version 17F113' as 'Xcode 26.6 / 17F113'."""
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    build = lines[1].split()[-1] if len(lines) > 1 else ""
    return f"{lines[0]} / {build}" if lines else ""


def run(argv: list[str]) -> str:
    return subprocess.run(argv, capture_output=True, text=True, check=True).stdout


def etime_seconds(text: str) -> int:
    """ps's etime ([[dd-]hh:]mm:ss) in seconds."""
    days, _, rest = text.strip().rpartition("-")
    seconds = 0
    for field in rest.split(":"):
        seconds = seconds * 60 + int(field)
    return seconds + int(days or 0) * 86400


_DEFAULT_SUBPROCESS_RUN = subprocess.run
_DEFAULT_RUN = run
_CLK_TCK = float(os.sysconf("SC_CLK_TCK")) if hasattr(os, "sysconf") else 100.0


def _linux_worker_started(now: float, pid: int, proc: str = "/proc") -> float | None:
    try:
        with open(f"{proc}/uptime", "r", encoding="ascii") as fh:
            uptime = float(fh.read().split()[0])
    except (OSError, ValueError, IndexError):
        return None
    cur = pid
    for _ in range(32):
        try:
            with open(f"{proc}/{cur}/stat", "rb") as fh:
                raw = fh.read()
        except OSError:
            return None
        lparen = raw.find(b"(")
        rparen = raw.rfind(b")")
        if lparen < 0 or rparen < 0:
            return None
        comm = raw[lparen + 1:rparen].decode("utf-8", "replace")
        fields = raw[rparen + 2:].split()
        if len(fields) < 20:
            return None
        if comm == "Runner.Worker":
            try:
                start_ticks = int(fields[19])
                elapsed = max(0.0, uptime - (start_ticks / _CLK_TCK))
                return now - int(elapsed)
            except ValueError:
                return None
        try:
            with open(f"{proc}/{cur}/cmdline", "rb") as fh:
                argv0 = fh.read().split(b"\x00", 1)[0].decode("utf-8", "replace")
            if os.path.basename(argv0) == "Runner.Worker":
                start_ticks = int(fields[19])
                elapsed = max(0.0, uptime - (start_ticks / _CLK_TCK))
                return now - int(elapsed)
        except (OSError, ValueError):
            pass
        try:
            cur = int(fields[1])
        except ValueError:
            return None
        if cur <= 1:
            return None
    return None


def worker_started(now: float, pid: int | None = None, ps=None) -> float | None:
    """When this job's Runner.Worker (the runner starts one per job) started, from ps: no API call."""
    pid = pid or os.getpid()
    if ps is None and sys.platform == "linux" and run is _DEFAULT_RUN and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        return _linux_worker_started(now, pid)
    ps = ps or (lambda p: run(["ps", "-o", "ppid=", "-o", "etime=", "-o", "comm=", "-p", str(p)]))
    for _ in range(32):
        try:
            ppid, etime, comm = ps(pid).strip().split(None, 2)
            if os.path.basename(comm) == "Runner.Worker":
                return now - etime_seconds(etime)
            pid = int(ppid)
        except (OSError, ValueError, subprocess.SubprocessError):
            return None
        if pid <= 1:
            return None
    return None


def jobs_read_started(environ, opener=urllib.request.urlopen) -> float | None:
    """The job's started_at from the run's jobs list: one GitHub API call, one try, JOBS_READ_TIMEOUT_S."""
    try:
        url = (f"https://api.github.com/repos/{environ['GITHUB_REPOSITORY']}/actions/runs/{environ['GITHUB_RUN_ID']}"
               f"/attempts/{environ.get('GITHUB_RUN_ATTEMPT', '1')}/jobs?per_page=100")
        request = urllib.request.Request(url, headers={"Authorization": f"Bearer {environ['GH_TOKEN']}",
                                                       "User-Agent": "cmux-hybrid-ref", "Accept": "application/vnd.github+json"})
        with opener(request, timeout=JOBS_READ_TIMEOUT_S) as response:
            jobs = json.load(response)["jobs"]
        started = next(j["started_at"] for j in jobs
                       if j.get("runner_name") == environ.get("RUNNER_NAME") and j.get("status") == "in_progress")
        return datetime.strptime(started, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()
    except Exception as e:  # a rate limit, a timeout, no such job: the start stays unknown
        print(f"hybrid-ref capture: the jobs read for the job's start failed: {str(e)[:200]}", file=sys.stderr)
        return None


def job_started(environ, now: float, worker=worker_started, jobs_read=jobs_read_started) -> tuple[float | None, str]:
    """The job's start and where it came from. The runner's worker process and the decide step's
    DECIDE_STARTED need no API call; the earlier of them stands (the decide step runs after checkout, which
    can retry for many minutes). The jobs read is the fallback when neither is known."""
    known = []
    started = worker(now)
    if started is not None:
        known.append((started, "the runner's worker process"))
    if (environ.get("DECIDE_STARTED") or "").isdigit():
        known.append((float(environ["DECIDE_STARTED"]), "the decide step"))
    if known:
        return min(known)
    started = jobs_read(environ)
    return (started, "the jobs read") if started is not None else (None, "nothing")


def job_budget(environ, now: float, **sources) -> tuple[float | None, str]:
    """(deadline, why): the capture's deadline, or None and why it is skipped."""
    started, source = job_started(environ, now, **sources)
    if started is None:
        return None, "the job's start is unknown"
    age = now - started
    if age > LATEST_START_S:
        return None, f"the job started {age / 60:.0f} minutes ago ({source}); a capture starts by minute {LATEST_START_S // 60}"
    return now + STEP_BUDGET_S, f"the job started {age / 60:.0f} minutes ago ({source})"


def key(repo: Path, environ=os.environ, toolchain: str | None = None) -> str:
    h = hashlib.sha256()

    def add(label: str, data: bytes) -> None:
        h.update(label.encode() + b"\0" + hashlib.sha256(data).hexdigest().encode() + b"\n")

    files = run(["git", "-C", str(repo), "ls-files", "-z", "--", *KEY_PATHS]).split("\0")
    for name in sorted(f for f in files if f and not KEY_SKIP.search(f)):
        add(name, (repo / name).read_bytes())
    for name, value in settings(environ).items():
        add("env:" + name, value.encode())
    if toolchain is None:
        toolchain = run(["xcodebuild", "-version"]) + run(["xcrun", "--sdk", "macosx", "--show-sdk-build-version"])
    add("toolchain", toolchain.encode())
    return h.hexdigest()


def drivers_and_lines(log: Path) -> tuple[list[str], set[str], str]:
    """The SwiftDriver task modules, the modules with a frontend compile line, and the xcodebuild line."""
    # A driver task names its target ("SwiftDriver cmux-next ..."), and its module is the
    # -module-name of the builtin-SwiftDriver line under it: they differ for the app (target
    # cmux-next, module cmux), and the frontend lines name the module.
    modules, compiled, command, target = [], set(), "", None
    with log.open(errors="replace") as lines:
        for raw in lines:
            line = raw.rstrip("\n")
            if line.startswith("xcodebuild command: ") and not command:
                command = line.removeprefix("xcodebuild command: ")
            match = DRIVER.match(line)
            if match:
                if target is not None:
                    modules.append(target)
                target = match.group(1)
                continue
            text = line.strip()
            if target is not None and text.startswith("builtin-SwiftDriver "):
                try:
                    argv = shlex.split(text)
                except ValueError:
                    argv = []
                name = argv[argv.index("-module-name") + 1] if "-module-name" in argv[:-1] else target
                modules.append(name)
                target = None
                continue
            if "/swift-frontend " not in text or " -frontend " not in text:
                continue
            try:
                argv = shlex.split(text)
            except ValueError:
                continue
            if argv and argv[0].endswith("swift-frontend") and "-c" in argv and "-module-name" in argv[:-1]:
                compiled.add(argv[argv.index("-module-name") + 1])
    if target is not None:
        modules.append(target)
    return modules, compiled, command


def write_tar(root: Path, out: Path, skip: re.Pattern, replace: dict[str, bytes] | None = None) -> None:
    """A gzip tar of root, paths relative to it, sorted, with fixed owners and mtimes: the same tree
    gives the same bytes. Symlinks stay links; replace swaps a file's content."""
    replace = replace or {}
    with open(out, "wb") as raw, gzip.GzipFile(fileobj=raw, mode="wb", compresslevel=1, mtime=0) as gz, \
            tarfile.open(fileobj=gz, mode="w", format=tarfile.PAX_FORMAT) as tar:
        for dirpath, dirnames, filenames in os.walk(root):
            rel_dir = os.path.relpath(dirpath, root)
            rel_dir = "" if rel_dir == "." else rel_dir
            dirnames[:] = sorted(d for d in dirnames if not skip.search(os.path.join(rel_dir, d)))
            # A directory link is added as a link and not walked; an empty folder is kept.
            links = [d for d in dirnames if os.path.islink(os.path.join(dirpath, d))]
            dirnames[:] = [d for d in dirnames if d not in links]
            for name in dirnames + sorted(filenames) + links:
                rel = os.path.join(rel_dir, name)
                if skip.search(rel):
                    continue
                path = os.path.join(dirpath, name)
                info = tar.gettarinfo(path, arcname=rel)
                info.uid = info.gid = 0
                info.uname = info.gname = ""
                info.mtime = 0
                if info.isfile() and rel in replace:
                    data = replace[rel]
                    info.size = len(data)
                    tar.addfile(info, io.BytesIO(data))
                elif info.isfile():
                    with open(path, "rb") as f:
                        tar.addfile(info, f)
                elif info.issym() or info.isdir():
                    info.mode = info.mode & 0o7777
                    tar.addfile(info)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def split(path: Path) -> list[Path]:
    """path itself when it fits a store file, else path.partNN pieces; their bytes in order are path's."""
    if path.stat().st_size <= PART_BYTES:
        return [path]
    parts = []
    with path.open("rb") as f:
        while chunk := f.read(PART_BYTES):
            part = path.with_name(f"{path.name}.part{len(parts):02d}")
            part.write_bytes(chunk)
            parts.append(part)
    path.unlink()
    return parts


def write_manifest(out: Path, manifest: dict, environ) -> None:
    """DIR/manifest.json, replaced whole (a step killed mid-write leaves the last one), and the step outputs."""
    tmp = out / "manifest.json.tmp"
    tmp.write_text(json.dumps(manifest, indent=1, sort_keys=True) + "\n")
    os.replace(tmp, out / "manifest.json")
    if environ.get("GITHUB_OUTPUT"):
        with open(environ["GITHUB_OUTPUT"], "a") as f:
            f.write(f"manifest={out / 'manifest.json'}\ncomplete={str(manifest['complete']).lower()}\n")


def upload_parts(parts: list[Path], lane: str, deadline: float, environ, clock=time.time) -> dict[str, str]:
    """Puts every part in the store, UPLOAD_WORKERS at a time, each bounded by the deadline; returns the parts
    that did not get there and why. The client does not self-update here (CMUX_CI_NO_UPDATE=1): an update
    mid-capture spent 106 s of run 45845663445's 8 minutes, and a capture is no place to test a new client."""
    from concurrent.futures import ThreadPoolExecutor
    client = environ.get("CMUX_CI_CLIENT") or str(Path.home() / ".local/bin/cmux-ci")
    env = {**os.environ, **environ, "CMUX_CI_NO_UPDATE": "1"}

    def put(part: Path) -> str | None:
        left = deadline - clock()
        if left <= 0:
            return "not started: the capture's time ran out"
        try:
            # Its own process group: the deadline stops the wrapper and the client under it together.
            proc = subprocess.Popen([client, "artifact-put", str(part), "--sha256", sha256_file(part), "--lane", lane],
                                    stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, env=env,
                                    start_new_session=True)
        except OSError as e:
            return f"the client did not start: {e}"
        try:
            _, err = proc.communicate(timeout=left)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, 9)
            proc.communicate()
            return f"stopped at the capture's deadline after {left:.0f} s"
        if proc.returncode:
            return f"cmux-ci artifact-put exited {proc.returncode}: {(err or '').strip()[-300:]}"
        return None

    with ThreadPoolExecutor(UPLOAD_WORKERS) as pool:
        results = list(pool.map(put, parts))
    return {p.name: why for p, why in zip(parts, results) if why}


def capture(a: argparse.Namespace, environ=os.environ, clock=time.time, budget=job_budget) -> int:
    out = Path(a.out)
    deadline = None
    if a.upload:
        deadline, why = budget(environ, clock())
        if deadline is None:
            print(f"::notice::REF capture skipped: {why}")
            return 0
        print(f"hybrid-ref capture: {why}; packing and uploading until {deadline - clock():.0f} s from now")
    out.mkdir(parents=True, exist_ok=True)
    # The build's paths go in the manifest; the files are read from the snapshot of them.
    ws, dd, log = Path(a.workspace), Path(a.derived_data), Path(a.log)
    read_ws, read_dd = Path(a.read_workspace or ws), Path(a.read_derived_data or dd)
    modules, compiled, command = drivers_and_lines(log)
    missing = sorted(set(modules) - compiled)
    manifest = {
        "schema": SCHEMA, "key": a.key, "sha": a.sha, "run_id": a.run_id, "lane": a.lane,
        "complete": bool(modules) and not missing, "modules": len(set(modules)), "missing": missing,
        "workspace": str(ws), "derived_data": str(dd),
        "tmpdir": environ.get("TMPDIR", ""), "runner": environ.get("RUNNER_NAME", ""),
        "os_build": run(["sw_vers", "-buildVersion"]).strip() if platform.system() == "Darwin" else "",
        "toolchain": {"xcode": xcode_version(run(["xcodebuild", "-version"])),
                      "developer_dir": run(["xcode-select", "-p"]).strip(),
                      "sdk_build": run(["xcrun", "--sdk", "macosx", "--show-sdk-build-version"]).strip()}
        if platform.system() == "Darwin" else {},
        # The diagnostics wrapper prints the line shell-quoted: OTHER_SWIFT_FLAGS=... stays one argument.
        "xcodebuild_command": command, "xcodebuild_args": shlex.split(command) if command else [],
        "settings": settings(environ),
        "blobs": {},
    }
    covered = manifest["complete"]
    if covered:
        # Written now, so a step that dies packing or uploading still leaves an incomplete manifest.
        manifest.update(complete=False, stage="packing")
        write_manifest(out, manifest, environ)
        replace = {}
        if settings(environ)["CMUX_NEXT_BROWSER_DATA_IMPORT"] == "compiled-out":
            replace[BROWSER_SOURCES] = (read_ws / BROWSER_SOURCES_COMPILED_OUT).read_bytes()
        packs = out / "packs"
        packs.mkdir(exist_ok=True)
        with log.open("rb") as src, open(packs / "xcodebuild.log.gz", "wb") as raw, \
                gzip.GzipFile(fileobj=raw, mode="wb", compresslevel=6, mtime=0) as dst:
            shutil.copyfileobj(src, dst)
        write_tar(read_dd / "Build/Intermediates.noindex", packs / "xcbuilddata.tgz",
                  re.compile(r"^(?!XCBuildData(/|$))"))
        write_tar(read_dd, packs / "build-noobj.tgz", DD_EXCLUDE)
        write_tar(read_ws, packs / "ws-src.tgz", WS_EXCLUDE, replace)
        shutil.copyfile(read_ws / RESOLVED, packs / "Package.resolved")
        uploads = []
        for pack in sorted(packs.iterdir()):
            whole = {"sha256": sha256_file(pack), "size": pack.stat().st_size}
            parts = split(pack)
            whole["parts"] = [{"name": p.name, "sha256": sha256_file(p) if len(parts) > 1 else whole["sha256"],
                               "size": p.stat().st_size} for p in parts]
            manifest["blobs"][pack.name] = whole
            uploads += parts
        unfinished = {}
        if a.upload:
            manifest["stage"] = "uploading"
            write_manifest(out, manifest, environ)
            started = clock()
            unfinished = upload_parts(uploads, a.lane, deadline, environ, clock)
            manifest["upload_s"] = round(clock() - started)
        if unfinished:
            manifest.update(stage="upload unfinished", unfinished=unfinished)
        else:
            manifest.pop("stage")
            manifest["complete"] = True
    write_manifest(out, manifest, environ)
    sizes = sum(b["size"] for b in manifest["blobs"].values())
    state = "complete" if manifest["complete"] else "INCOMPLETE" + (f" ({manifest['stage']})" if "stage" in manifest else "")
    print(f"hybrid-ref capture {a.key[:12]}: {state}, "
          f"{manifest['modules']} modules, {len(missing)} without a frontend line, {sizes >> 20} MiB packed"
          + (f", uploaded in {manifest['upload_s']} s" if "upload_s" in manifest else "")
          + ("" if not missing else ": " + ", ".join(missing[:20])))
    for name, why in sorted(manifest.get("unfinished", {}).items()):
        print(f"::warning title=REF capture upload unfinished::{name}: {why}")
    return 1 if manifest.get("unfinished") else 0


class LookupFailed(Exception):
    pass


def rate_limited(status: int, headers, body: str) -> bool:
    return status == 429 or (status == 403 and (headers.get("x-ratelimit-remaining") == "0"
                                                 or headers.get("retry-after") is not None
                                                 or "rate limit" in body.lower()))


def retry_wait(status: int, headers, body: str, attempt: int, now: float) -> float | None:
    """Seconds to wait before retrying a failed artifact lookup; None when retrying cannot help."""
    if rate_limited(status, headers, body):
        if (headers.get("retry-after") or "").isdigit():
            return max(1.0, float(headers["retry-after"]))
        if headers.get("x-ratelimit-remaining") == "0" and (headers.get("x-ratelimit-reset") or "").isdigit():
            return max(1.0, float(headers["x-ratelimit-reset"]) - now + 1)
        # A secondary limit with no header: GitHub asks for at least a minute.
        return 60.0 * (attempt + 1)
    if status == 0 or status >= 500:
        return min(15.0 * 2 ** attempt, 120.0)
    return None


def incomplete_name(key: str) -> str:
    """The artifact name of an incomplete capture's manifest (the workflow's upload step)."""
    return f"hybrid-ref-capture-incomplete-{key}"


def _ordered_tokens(token: str, spares) -> list[str]:
    return list(dict.fromkeys(t for t in (token, *spares) if t))


def have(key: str, repo: str, token: str, budget: float = 600, opener=urllib.request.urlopen,
         sleep=time.sleep, clock=time.time, *, spares=()) -> tuple[int, int]:
    """(complete, recent_incomplete) captures of KEY (see the module doc); raises LookupFailed."""
    start = clock()
    token_state = {"tokens": _ordered_tokens(token, spares), "index": 0}
    complete = _count(f"hybrid-ref-capture-{key}", 13 * 24, repo, token, start + budget, opener, sleep, clock,
                      token_state=token_state)
    incomplete = _count(incomplete_name(key), 24, repo, token, start + budget, opener, sleep, clock,
                        token_state=token_state)
    return complete, incomplete


def _count(name: str, hours: float, repo: str, token: str, deadline: float, opener, sleep, clock, *,
           spares=(), token_state=None) -> int:
    url = f"https://api.github.com/repos/{repo}/actions/artifacts?name={name}&per_page=100"
    token_state = token_state or {"tokens": _ordered_tokens(token, spares), "index": 0}
    tokens = token_state["tokens"] or [token]
    for attempt in range(1000):
        active = tokens[token_state["index"]]
        request = urllib.request.Request(url, headers={"Authorization": f"Bearer {active}", "User-Agent": "cmux-hybrid-ref",
                                                       "Accept": "application/vnd.github+json"})
        try:
            with opener(request, timeout=30) as response:
                artifacts = json.load(response)["artifacts"]
            since = (datetime.fromtimestamp(clock(), timezone.utc) - timedelta(hours=hours)).strftime("%Y-%m-%dT%H:%M:%SZ")
            return sum(1 for a in artifacts if a.get("expired") is False and a.get("created_at", "") >= since)
        except urllib.error.HTTPError as e:
            status, headers = e.code, {k.lower(): v for k, v in (e.headers or {}).items()}
            try:
                body = e.read().decode(errors="replace")
            except Exception as read_error:  # a truncated error body (IncompleteRead) is still this status
                body = f"(error body unreadable: {read_error!r})"
            finally:
                e.close()
        except (urllib.error.URLError, OSError, ValueError, KeyError) as e:
            status, headers, body = 0, {}, str(e)
        reason = f"HTTP {status}: {body.strip()[:200]}" if status else body
        if rate_limited(status, headers, body) and token_state["index"] + 1 < len(tokens):
            token_state["index"] += 1
            print(f"hybrid-ref have: {reason}; retrying with spare token", file=sys.stderr)
            continue
        wait = retry_wait(status, headers, body, attempt, clock())
        if wait is None or clock() + wait > deadline:
            raise LookupFailed(f"artifact lookup {name[:40]} failed after {attempt + 1} attempt(s): {reason}")
        print(f"hybrid-ref have: {reason}; retrying in {wait:.0f} s", file=sys.stderr)
        job_deadline.sleep(wait, "artifact count (rate limit)", sleep=sleep)
    raise LookupFailed("unreachable")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    k = sub.add_parser("key")
    k.add_argument("repo")
    c = sub.add_parser("capture")
    for name in ("--log", "--workspace", "--derived-data", "--sha", "--key", "--out"):
        c.add_argument(name, required=True)
    c.add_argument("--run-id", type=int, required=True)
    c.add_argument("--read-workspace", help="where to read the workspace from (a snapshot of --workspace)")
    c.add_argument("--read-derived-data", help="where to read DerivedData from (a snapshot of --derived-data)")
    c.add_argument("--lane", default="hybrid-ref-dev")
    c.add_argument("--upload", action="store_true")
    h = sub.add_parser("have")
    h.add_argument("--key", required=True)
    h.add_argument("--repo", required=True)
    h.add_argument("--budget", type=float, default=600)
    a = parser.parse_args(argv)
    if a.cmd == "key":
        print(key(Path(a.repo)))
        return 0
    if a.cmd == "have":
        try:
            token = os.environ["GH_TOKEN"]
            spares = [t for t in os.environ.get("GH_TOKEN_SPARES", "").split() if t != token]
            complete, incomplete = have(a.key, a.repo, token, a.budget, spares=spares)
            print(f"complete={complete}\nrecent_incomplete={incomplete}")
        except LookupFailed as e:
            print(f"hybrid_ref_capture: {e}", file=sys.stderr)
            return 1
        return 0
    return capture(a)


if __name__ == "__main__":
    sys.exit(main())
